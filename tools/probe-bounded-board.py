#!/usr/bin/env python3
"""Causal board-motion replay at 16 fps. Uses only the preceding 4 s of board frames.

Pass stable scoreboard transition times (relative to the Mac video). Latency is a
video-time budget, not an end-to-end live benchmark. A visual candidate does not
establish timing of a release or allocate a score change to a single throw.
"""
import argparse
from collections import deque
from importlib import import_module
import json
import math
from pathlib import Path
import subprocess

import numpy as np

board = import_module("probe-auto-impact")
FPS = board.FPS
WINDOW_S = .8
DEADLINE_S = 1.7
HISTORY = 4*FPS


def explain(times, candidates, available=None):
    links = [{k for k in candidates if abs(k-t)<=WINDOW_S} for t in times]
    return [next(iter(link)) if len(link)==1 and
            sum(bool(link & other) for other in links)==1 and
            (available is None or link <= available[i]) else None for i,link in enumerate(links)]


def replay(folder, times):
    setup = json.loads((folder/"three-sync-request.json").read_text())["board_calibration"]
    w,h = setup["frameWidth"],setup["frameHeight"]
    cal = setup["calibration"]
    marks = cal["landmarks"][:4]
    pad = 20
    x = max(0,int(min(p["x"] for p in marks)*w)-pad)//2*2
    y = max(0,int(min(p["y"] for p in marks)*h)-pad)//2*2
    x1 = min(w,int(max(p["x"] for p in marks)*w)+pad)//2*2
    y1 = min(h,int(max(p["y"] for p in marks)*h)+pad)//2*2
    width,height = x1-x,y1-y
    if not (40<=width<=1000 and 40<=height<=1000):
        raise ValueError("invalid board crop")
    ow,oh=300,max(50,min(340,round(300*height/width)))
    ix,iy = np.meshgrid((x+(np.arange(ow)+.5)*width/ow)/w,(y+(np.arange(oh)+.5)*height/oh)/h)
    u,v=board.projection(cal["map"]["h"],ix,iy)
    valid=u*u+v*v<1
    frame_size=ow*oh*3
    history=deque(maxlen=HISTORY)
    seen=set()
    end=math.ceil((times[-1]+DEADLINE_S)*FPS)
    completed=[]
    next_event=0
    with subprocess.Popen(["ffmpeg","-v","error","-nostdin","-i",str(folder/"mac.mov"),
                           "-vf",f"fps={FPS},crop={width}:{height}:{x}:{y},scale={ow}:{oh},format=rgb24",
                           "-frames:v",str(end+1),"-f","rawvideo","-"],stdout=subprocess.PIPE) as proc:
        for index in range(end+1):
            payload=proc.stdout.read(frame_size)
            if len(payload)!=frame_size:
                break
            history.append(np.frombuffer(payload,np.uint8).reshape(oh,ow,3))
            if next_event>=len(times) or index<math.floor((times[next_event]+DEADLINE_S)*FPS):
                continue
            base=index-len(history)+1
            seen.update((base+k)/FPS for k in board.detect(np.stack(history),valid))
            while next_event<len(times) and index>=math.floor((times[next_event]+DEADLINE_S)*FPS):
                completed.append((times[next_event],index/FPS,frozenset(seen)))
                next_event+=1
        if proc.wait(timeout=5)!=0:
            raise RuntimeError("video decoding failed")
    # A shared cue is ambiguous rather than assigned to the earliest scoreboard update.
    matches=explain(times,seen,[row[2] for row in completed]+[set()]*(len(times)-len(completed)))
    return [{"score_time_s":t,"motion_time_s":k,"analysis_through_s":deadline}
            for (t,deadline,_),k in zip(completed,matches)]


if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("session",type=Path,nargs="?")
    p.add_argument("times",type=float,nargs="*")
    p.add_argument("--self-test",action="store_true")
    arg=p.parse_args()
    if arg.self_test:
        assert explain([1.1,1.5],[1.0])==[None,None]
        assert explain([1.1,3],[1.0,1.2,3.2])==[None,3.2]
        assert explain([1.1],[1.2])==[1.2]
        assert explain([1.1],[1.2],[set()])==[None]
        print("ambiguous shared cues and unique matches passed")
    elif not arg.session or not arg.times or any(not math.isfinite(t) or t<0 for t in arg.times) or sorted(set(arg.times))!=arg.times:
        p.error("provide a session and distinct increasing times in seconds")
    else:
        print(json.dumps(replay(arg.session,arg.times),indent=2))
