#!/usr/bin/env python3
"""Propose tips from calibrated footage and scoreboard-corroborated motion.

Read local input only. The DARTSLIVE display is the score source. Geometry is diagnostic only;
a disagreement never changes the score or moves/deletes a tip.
No confidence is implied by a matching score. Review every proposed point.
Requires NumPy and ffmpeg; Pillow is needed only to write a review sheet.
"""
import argparse
import json
from pathlib import Path
import subprocess
from importlib import import_module

import numpy as np

board = import_module("probe-auto-impact")


def read_frames(movie, box, t):
    x, y, w, h = box
    # At 24 fps use a short temporal median to suppress encoding noise.
    result = subprocess.check_output([
        "ffmpeg", "-nostdin", "-v", "error", "-ss", str(max(0, t)), "-i", str(movie),
        "-vf", f"crop={w}:{h}:{x}:{y},fps=24,format=rgb24",
        "-frames:v", "5", "-f", "rawvideo", "-",
    ])
    frames = np.frombuffer(result, np.uint8).reshape(-1, h, w, 3)
    if len(frames) < 4:
        raise ValueError("insufficient frames for a stable comparison")
    return np.median(frames, axis=0)


def score_grid(u, v, rings):
    r = np.hypot(u, v)
    a = np.floor((np.arctan2(u, -v) % (2*np.pi))/(np.pi/10)+.5).astype(int)%20
    _, bull, triple_in, triple_out, double_in = rings
    sector = np.asarray(board.SECTORS)[a]
    return np.where(r>1, 0, np.where(r<bull, 50,
        sector*np.where(r>=double_in, 2, np.where((r>=triple_in)&(r<triple_out), 3, 1))))


def previous_objects(clear, before, valid):
    delta=before-clear
    delta-=np.median(delta[valid],axis=0)
    old=np.linalg.norm(delta,axis=-1)>23
    if np.count_nonzero(old & valid) > .12*valid.sum():
        return None  # A moved camera or broad lighting change is not an object mask.
    padded=np.pad(old,2)
    h,w=old.shape
    return np.logical_or.reduce([padded[y:y+h,x:x+w] for y in range(5) for x in range(5)])


def estimate(before, after, valid, old=None):
    delta = after - before
    delta -= np.median(delta[valid], axis=0)
    strength = np.linalg.norm(delta, axis=-1)
    green = (after[...,1] - after[...,0] > 8) & (after[...,1] - after[...,2] > 15)
    green &= (delta[...,1] - .6*np.maximum(delta[...,0],delta[...,2]) > 10) & (strength > 22)
    # A flight can project slightly outside the scoring area. Exclude big illumination changes.
    ys, xs = np.where(green)
    if not 12 <= len(xs) <= .035*valid.sum():
        return None, "no_isolated_new_green"
    pts = np.column_stack((xs, ys))
    if np.ptp(pts, axis=0).max() > min(valid.shape)*.28:
        return None, "scattered_green"
    c = np.median(pts, axis=0)
    yy, xx = np.indices(valid.shape)
    dy, dx = yy-c[1], xx-c[0]
    rad = np.hypot(dx,dy)
    max_len = min(valid.shape)*.36
    # Sweep straight axes away from the flight; only retain axes supported by changed shaft pixels.
    shaft = (strength>24) & ~green & (rad<max_len) & (rad>7)
    if old is not None:
        shaft &= ~old
    qy,qx = np.where(shaft)
    rays = []
    for a in np.linspace(0,2*np.pi,180,endpoint=False):
        ca,sa = np.cos(a),np.sin(a)
        along = dx[qy,qx]*ca + dy[qy,qx]*sa
        across = np.abs(-dx[qy,qx]*sa+dy[qy,qx]*ca)
        keep=(along>8)&(across<=3.2)
        if not np.any(keep):
            continue
        hist=np.bincount((along[keep]/4).astype(int), minlength=int(max_len/4)+1)
        first = next((j for j in (2,3,4) if hist[j]>=2), None)
        if first is None:
            continue
        end=first
        for j in range(first+1,len(hist)):
            if hist[j]>=2:
                if j-end>2:
                    break
                end=j
        support=np.count_nonzero(hist[first:end+1]>=2)
        if end<5 or support<4:
            continue
        dist=(end+.5)*4
        if dist<np.percentile((pts-c) @ np.array([ca,sa]), 95)+8:
            continue
        x,y=np.round(c + dist*np.array([ca,sa])).astype(int)
        if not (0<=x<valid.shape[1] and 0<=y<valid.shape[0] and valid[y,x]):
            continue
        rays.append((support,dist,int(x),int(y)))
    if not rays:
        return None, "no_supported_shaft"
    strongest=max(rays, key=lambda r:(r[0],r[1]))
    point=strongest[2:]
    if any(r[0]==strongest[0] and np.hypot(r[2]-point[0],r[3]-point[1])>14 for r in rays):
        return None, "ambiguous_tip"
    return point, "provisional"


def run(folder, events, review=None, clear_at=None):
    setup=json.loads((folder/"three-sync-request.json").read_text())["board_calibration"]
    cal=setup["calibration"]
    w,h=setup["frameWidth"],setup["frameHeight"]
    movie=folder/"mac.mov"
    stream=subprocess.check_output(["ffprobe","-v","error","-select_streams","v:0",
        "-show_entries","stream=width,height","-of","csv=p=0",str(movie)]).decode().strip()
    if stream != f"{w},{h}":
        raise ValueError("video dimensions differ from calibration")
    marks=cal["landmarks"][:4]
    pad=14
    x=max(0,int(min(p["x"] for p in marks)*w)-pad)//2*2
    y=max(0,int(min(p["y"] for p in marks)*h)-pad)//2*2
    xx=min(w,int(max(p["x"] for p in marks)*w)+pad)//2*2
    yy=min(h,int(max(p["y"] for p in marks)*h)+pad)//2*2
    box=(x,y,xx-x,yy-y)
    ix,iy=np.meshgrid((x+np.arange(xx-x)+.5)/w,(y+np.arange(yy-y)+.5)/h)
    u,v=board.projection(cal["map"]["h"],ix,iy)
    radius=np.hypot(u,v)
    valid=radius<=1
    scores=score_grid(u,v,cal["ringRadii"])
    clear=read_frames(movie,box,clear_at) if clear_at is not None else None
    rows, pictures=[],[]
    for event in events:
        k=event["board_time_s"]
        t=event["time_s"]
        target=event["score_delta"]
        row={"score":target,"score_source":"dartslive_display","score_time_s":t,"board_time_s":k,
             "tip":None,"needs_review":True,"status":"no_unique_motion_event"}
        if k is not None and 0<target<=60:
            before=read_frames(movie,box,min(t,k)-.55)
            after=read_frames(movie,box,max(t,k)+.33)
            old=previous_objects(clear,before,valid) if clear is not None else None
            point,status=estimate(before,after,valid,old)
            row["prior_object_mask_used"]=old is not None
            row["status"]=status
            if point is not None:
                px,py=point
                optical_score=int(scores[py,px])
                row["tip"]={"board_xy":[float(u[py,px]),float(v[py,px])],
                            "candidate_distance_mm":round(float(radius[py,px])*cal["diameterMM"]/2,1),
                            "geometry_score":optical_score}
                row["score_agrees"]=optical_score==target
            if review:
                pictures.append((row,before,after,point))
        rows.append(row)
    if review and pictures:
        make_review(review,pictures,valid)
    return rows


def make_review(path, pictures, valid):
    from PIL import Image, ImageDraw
    h,w=valid.shape
    out=Image.new("RGB",(max(w*2+36,650),(h+44)*len(pictures)+54),"#131925")
    draw=ImageDraw.Draw(out)
    draw.text((12,10),"DART IMPACT REVIEW  /  OFFLINE  /  UNVERIFIED",fill="#ffffff")
    draw.text((12,29),"BEFORE",fill="#9eacc0")
    draw.text((w+24,29),"AFTER / ORANGE: BOARD MAP NEEDS REVIEW",fill="#9eacc0")
    for n,(row,before,after,point) in enumerate(pictures,1):
        top=47+(n-1)*(h+44)
        # Discard every pixel outside the calibrated scoring area.
        for j,im in enumerate((before,after)):
            out.paste(Image.fromarray(np.where(valid[...,None],im,19).astype(np.uint8)),(12+(w+12)*j,top))
        if point:
            color="#00f4ff" if row["score_agrees"] else "#ffaa54"
            px,py=point[0]+w+24,point[1]+top
            draw.ellipse((px-7,py-7,px+7,py+7),outline=color,width=2)
            draw.line((px-4,py,px+4,py),fill=color,width=1)
            draw.line((px,py-4,px,py+4),fill=color,width=1)
        label=f"#{n} | DARTSLIVE +{row['score']} pt | motion cue {row['board_time_s']:.2f} s"
        tip=row["tip"]
        if tip:
            label+=f" | board map {tip['geometry_score']} | ~{tip['candidate_distance_mm']:.0f} mm (unverified)"
        else:
            label+=" | no reliable tip candidate"
        draw.text((12,top+h+10),label,fill="#ffffff")
    out.save(path)


def self_test():
    dims=(160,160)
    before=np.full((*dims,3),50.)
    after=before.copy()
    after[75:84,40:50]=[110,210,30]
    after[78:82,50:87]=[130,130,130]
    valid=np.ones(dims,bool)
    point,status=estimate(before,after,valid)
    assert status=="provisional" and np.hypot(point[0]-86,point[1]-80)<7, (point,status)
    assert estimate(before,before,valid)[0] is None
    old=before.copy()
    old[78:82,69:91]=0
    mask=previous_objects(before,old,valid)
    assert mask[80,75] and not mask[50,50]
    broad=old.copy()
    broad[:, :50]=12
    assert previous_objects(before,broad,valid) is None
    print("supported tip, unchanged board, prior object mask and invalid reference passed")


if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("session",type=Path,nargs="?")
    p.add_argument("score_events",type=Path,nargs="?")
    p.add_argument("--review-png",type=Path)
    p.add_argument("--clear-board-at",type=float,help="Reference seconds with no darts, same camera pose")
    p.add_argument("--self-test",action="store_true")
    a=p.parse_args()
    if a.self_test:
        self_test()
    elif a.session is None or a.score_events is None:
        p.error("a session and score-event JSON are required")
    elif a.clear_board_at is not None and (not np.isfinite(a.clear_board_at) or a.clear_board_at<0):
        p.error("clear-board time must be finite and nonnegative")
    else:
        out=run(a.session,json.loads(a.score_events.read_text())["scoring_events"],a.review_png,a.clear_board_at)
        print(json.dumps(out,indent=2,allow_nan=False))
