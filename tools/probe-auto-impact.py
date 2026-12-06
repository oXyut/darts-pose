#!/usr/bin/env python3
"""Replay one calibrated PoseTrack session without manual annotations.

Experimental: uses persistent local changes on the board to propose impact times.
An optional tip estimate currently assumes a contrasting green flight; it is never a confirmed hit.
Requires Python + NumPy and ffmpeg. Files are read locally and never modified.
"""
import argparse
import json
import math
from pathlib import Path
import subprocess

import numpy as np

FPS = 16
SECTORS = (20, 1, 18, 4, 13, 6, 10, 15, 2, 17, 3, 19, 7, 16, 8, 11, 14, 9, 12, 5)


def projection(matrix, x, y):
    a, b, c, d, e, f, g, h, i = matrix
    den = g * x + h * y + i
    with np.errstate(divide="ignore", invalid="ignore"):
        return (a * x + b * y + c) / den, (d * x + e * y + f) / den


def detect(frames, mask):
    if len(frames) < FPS or mask.sum() < 150:
        return []
    # Medians on each side ignore momentary shadows, the approach of a hand and board vibration.
    n = mask.sum()
    gray = frames[..., 0].astype(np.float32)*.213 + frames[..., 1]*.715 + frames[..., 2]*.072
    board = gray[:, mask]
    found = []
    for k in range(8, len(board)-16):
        before = np.median(board[k-8:k-3], axis=0)
        after = np.median(board[k+3:k+8], axis=0)
        delta = after-before
        candidate = np.abs(delta-np.median(delta))>24
        area = candidate.sum()
        if not max(9, .002*n) <= area <= .055*n:
            continue
        pos = np.column_stack(np.where(mask))[candidate]
        span = np.ptp(pos, axis=0)
        if np.any(span > np.asarray(mask.shape)*.50):
            continue
        stable = np.median(board[k+10:k+16], axis=0)-before
        durable = np.abs(stable-np.median(stable))>18
        if np.count_nonzero(candidate & durable)/area < .55:
            continue
        found.append((int(area), k))
    selected = []
    for strength, k in sorted(found, reverse=True):
        if all(abs(k-other) >= FPS for _, other in selected):
            selected.append((strength, k))
    return sorted(k for _, k in selected)


def suggest_tip(frames, k, mask):
    before = np.median(frames[k-8:k-3], axis=0)
    after = np.median(frames[k+5:k+10], axis=0)
    delta = after-before
    delta -= np.median(delta[mask], axis=0)
    strength = np.linalg.norm(delta, axis=-1)
    green = (after[...,1]-after[...,0]>8) & (after[...,1]-after[...,2]>14)
    green &= (delta[...,1]-.6*np.maximum(delta[...,0],delta[...,2])>11) & (strength>16) & mask
    y, x = np.where(green)
    if not 15 <= len(x) <= .048*mask.sum() or np.ptp(x)>frames.shape[2]*.23 or np.ptp(y)>frames.shape[1]*.23:
        return None
    center = np.array([np.median(x),np.median(y)])
    yy,xx = np.indices(mask.shape)
    nearby = np.hypot(xx-center[0],yy-center[1]) < min(mask.shape)*.21
    pts = np.column_stack(np.where((strength>32) & mask & nearby))[:,::-1]
    if len(pts)<25:
        return None
    mean = pts.mean(axis=0)
    eig, vec = np.linalg.eigh(np.cov((pts-mean).T))
    if eig[-1]/max(1,eig[0]) < 2.5:
        return None
    axis = vec[:,-1]
    positions = (pts-mean)@axis
    ends = [mean+i*axis for i in np.percentile(positions,[.4,99.6])]
    ends.sort(key=lambda q: np.linalg.norm(q-center))
    near, far = [np.linalg.norm(q-center) for q in ends]
    if not far>max(12,1.45*near):
        return None
    return ends[-1]


def replay(folder):
    def read(name): return json.loads((folder/name).read_text())
    run = read("three-sync-request.json")
    setup = run["board_calibration"]
    cal = setup["calibration"]
    reference_w, reference_h = setup["frameWidth"], setup["frameHeight"]
    camera = folder/"mac.mov"
    probe = subprocess.check_output(["ffprobe","-v","error","-select_streams","v:0","-show_entries",
        "stream=width,height","-of","json",str(camera)])
    v = json.loads(probe)["streams"][0]
    w, h = v["width"], v["height"]
    if (w,h) != (reference_w,reference_h):
        raise ValueError("video dimensions differ from calibration")
    points = cal["landmarks"][:4]
    pad = 20
    x0 = max(0,int(min(k["x"] for k in points)*w)-pad)//2*2
    y0 = max(0,int(min(k["y"] for k in points)*h)-pad)//2*2
    x1 = min(w,int(max(k["x"] for k in points)*w)+pad)//2*2
    y1 = min(h,int(max(k["y"] for k in points)*h)+pad)//2*2
    crop_w,crop_h = x1-x0,y1-y0
    if not (40<=crop_w<=1000 and 40<=crop_h<=1000):
        raise ValueError("invalid board crop")
    out_w,out_h = 300, max(50,min(340,round(300*crop_h/crop_w)))
    data = subprocess.check_output(["ffmpeg","-nostdin","-v","error","-t","40","-i",str(camera),"-vf",
        f"fps={FPS},crop={crop_w}:{crop_h}:{x0}:{y0},scale={out_w}:{out_h},format=rgb24","-f","rawvideo","-"])
    frames = np.frombuffer(data,dtype=np.uint8).reshape(-1,out_h,out_w,3)
    px,py = np.meshgrid((x0+(np.arange(out_w)+.5)*crop_w/out_w)/w,
                        (y0+(np.arange(out_h)+.5)*crop_h/out_h)/h)
    u,v = projection(cal["map"]["h"],px,py)
    mask = u*u+v*v < 1.0
    events = []
    for k in detect(frames,mask):
        result={"candidate_time_mac_video_s":round(k/FPS,3),"placement":None,"needs_review":True}
        tip=suggest_tip(frames,k,mask)
        if tip is not None:
            qx=(x0+(tip[0]+.5)*crop_w/out_w)/w
            qy=(y0+(tip[1]+.5)*crop_h/out_h)/h
            tx,ty=projection(cal["map"]["h"],qx,qy)
            r=float(np.hypot(tx,ty)); angle=math.atan2(tx,-ty)%(2*math.pi)
            i=math.floor(angle/(math.pi/10)+.5)%20
            _,bull,tri_in,tri_out,dbl=cal["ringRadii"]
            if r<=1:
                points=50 if r<bull else (2 if r>=dbl else 3 if tri_in<=r<tri_out else 1)*SECTORS[i]
                result["placement"]={"method":"experimental_green_flight_axis","candidate_points":points,
                    "candidate_distance_mm":round(r*cal["diameterMM"]/2,1)}
        events.append(result)
    return events


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder",type=Path)
    args=parser.parse_args()
    print(json.dumps(replay(args.folder),indent=2,allow_nan=False))

if __name__=="__main__":
    main()
