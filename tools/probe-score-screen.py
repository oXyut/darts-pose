#!/usr/bin/env python3
"""Replay score transitions and match them to independent board-motion candidates.

This is a diagnostic with operator-supplied digit templates. It is not generic OCR.
All time values are seconds from the start of the Mac recording; no file is modified or uploaded.
"""
import argparse
import json
from pathlib import Path
import subprocess
import numpy as np

FPS = 24


def normalized(rows):
    return (rows - rows.mean(axis=1,keepdims=True))/(rows.std(axis=1,keepdims=True)+.001)


def score_transitions(frames, templates, confidence=.78, stable_frames=7):
    scores = sorted(templates)
    refs = normalized(np.stack([templates[k] for k in scores]).reshape(len(scores),-1))
    signal = normalized(frames.reshape(len(frames),-1).astype(np.float32))
    matches = signal @ refs.T / signal.shape[1]
    order = np.argsort(matches,axis=1)
    pos = order[:,-1]
    best = matches[np.arange(len(pos)),pos]
    gap = best-matches[np.arange(len(pos)),order[:,-2]]
    confirmed = None
    streak = 0
    prior = None
    out = []
    for i, index in enumerate(pos):
        value = scores[index] if best[i]>=confidence and gap[i]>.055 else None
        if value is None:
            prior, streak = None, 0
            continue
        streak = streak+1 if value==prior else 1
        prior = value
        if streak==stable_frames and value!=confirmed:
            if confirmed is not None:
                out.append({"from":confirmed,"to":value,"time_s":round((i-stable_frames+1)/FPS,3)})
            confirmed = value
    return out


def attach_board_cues(transitions, board, window=.8):
    """Match only an unambiguous, unused board cue. An unscored throw can still exist."""
    avail = set(range(len(board)))
    out = []
    for t in transitions:
        if t["to"]<=t["from"]:
            continue # resets are not impacts.
        nearby = [j for j in avail if abs(board[j]-t["time_s"])<=window]
        selected=nearby[0] if len(nearby)==1 else None
        if selected is not None:
            avail.remove(selected)
        out.append({**t,"score_delta":t["to"]-t["from"],"board_time_s":board[selected] if selected is not None else None,
                    "basis":"score_and_motion" if selected is not None else "score_only_or_ambiguous"})
    return out,[board[j] for j in sorted(avail)]


def self_test():
    # Invalid / animated frames cannot create a transition; a stable reset is not a hit.
    refs = {k:np.random.default_rng(k).random((12,14))*255 for k in (0,8,27,34)}
    movie = np.stack([*([refs[0]]*12),np.ones((12,14))*50,*([refs[8]]*9),*([refs[27]]*10),*([refs[34]]*10),*([refs[0]]*10)])
    t=score_transitions(movie,refs)
    assert [(w["from"],w["to"]) for w in t]==[(0,8),(8,27),(27,34),(34,0)]
    matched,unused=attach_board_cues(t,[t[0]["time_s"],10],window=.01)
    assert len(matched)==3 and matched[0]["board_time_s"] is not None and unused==[10]
    print("stable transitions, reset, and unmatched board cues passed")


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("movie",type=Path,nargs="?")
    p.add_argument("--crop",nargs=4,type=int,metavar=("X","Y","W","H"))
    p.add_argument("--sample",action="append",help="Digit label and reference time as score:seconds")
    p.add_argument("--board",type=Path,help="JSON array from probe-auto-impact.py")
    p.add_argument("--self-test",action="store_true")
    args=p.parse_args()
    if args.self_test:
        self_test()
        return
    if args.movie is None or not args.crop or len(args.sample or [])<2:
        p.error("pass a movie, a score crop, and at least two examples")
    x,y,w,h=args.crop
    if min(x,y)<0 or min(w,h)<16:
        p.error("invalid score crop")
    data=subprocess.check_output(["ffmpeg","-nostdin","-v","error","-t","40","-i",str(args.movie),"-vf",
               f"fps={FPS},crop={w}:{h}:{x}:{y},scale=50:46,format=gray","-f","rawvideo","-"])
    frames=np.frombuffer(data,np.uint8).reshape(-1,46,50)
    templates={}
    for spec in args.sample:
        label,t=spec.split(":")
        at=int(float(t)*FPS)
        if not 0<=at<=len(frames)-8:
            p.error("sample time outside captured frames")
        templates[int(label)]=np.median(frames[at:at+8],axis=0)
    if len(templates)<2:
        p.error("distinct score samples are required")
    t=score_transitions(frames,templates)
    board=[] if args.board is None else [e["candidate_time_mac_video_s"] for e in json.loads(args.board.read_text())]
    out, left=attach_board_cues(t,board)
    print(json.dumps({"transition_method":"labeled_templates_not_general_ocr",
          "scoring_events":out,"unmatched_board_candidates_s":left},indent=2))


if __name__=="__main__":
    main()
