#!/usr/bin/env python3
"""Compare Jev and OpenAI Decisions as reviewers of precomputed dart-tip candidates.

Without --send, nothing is uploaded; the plan does not print image bytes or credentials.
Pair only board-only crops (no people, reflections, scores, or metadata) and use identical crops for both providers.
"""
import argparse
import base64
import json
import os
from pathlib import Path
import re
import struct
import time
from urllib import error, request

PROVIDERS = {
    "jev": ("https://api.getjevai.com/v1/decisions","JEV_API_KEY"),
    "openai": ("https://api.openai.com/v1/decisions","OPENAI_API_KEY"),
}
RULES = ("Image 1 is the dartboard before a possible throw. Image 2 is the dartboard after it."
         " Candidate circles labeled A through D are overlays, not evidence. Judge a circle true only"
         " when its center marks the NEW dart's contact point on the board, never the flight, an old dart,"
         " a shadow, or the middle of its shaft. If the contact point is not visibly distinguishable, mark all false."
         " Do not infer the contact point from the position of a printed sector number or the score.")
QUESTIONS = {"new_dart_visible": "Is there a clearly visible new dart in the second image compared to the first?",
             **{f"tip_{k.lower()}": f"Is the center of candidate circle {k} on the new dart's visible tip in the second image?" for k in "ABCD"}}


def load_crop(path):
    # Use PNG so the exact same provider inputs are used. Keep image count and size bounded.
    if path.stat().st_size > 1_500_000:
        raise ValueError("board crop too large")
    data = path.read_bytes()
    if len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        raise ValueError("board crop must be a PNG")
    w,h = struct.unpack(">II",data[16:24])
    if not (256<=w<=900 and 256<=h<=900):
        raise ValueError("both crop dimensions should be 256–900px")
    # Keep this input contract narrow; caller must visually verify board-only crops.
    return "data:image/png;base64," + base64.b64encode(data).decode("ascii"),(w,h)


def payload(which, before, after):
    if which == "jev":
        return {"state":[RULES,*({"type":"image_url","image_url":{"url":u}} for u in (before,after))],
                "questions":{key:{"type":"noul","instructions":rules} for key,rules in QUESTIONS.items()}}
    if which=="openai":
        return {"model":"gpt-6-luna","input":[{"role":"user","content":[{"type":"input_text","text":RULES},
                *({"type":"input_image","image_url":u} for u in (before,after))]}],
                "questions":[{"type":"predicate","name":key,"instructions":rules} for key,rules in QUESTIONS.items()]}
    raise ValueError("unsupported provider")


class RefuseRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("before",type=Path)
    p.add_argument("after_marked",type=Path)
    p.add_argument("--provider",choices=tuple(PROVIDERS),required=True)
    p.add_argument("--send",action="store_true",help="Opt in to one billable request and upload both images")
    args=p.parse_args()
    before, before_size=load_crop(args.before)
    after, after_size=load_crop(args.after_marked)
    url,env=PROVIDERS[args.provider]
    body=json.dumps(payload(args.provider,before,after),ensure_ascii=False).encode()
    if len(body)>4_000_000:
        raise SystemExit("Combined request exceeds 4 MB")
    if not args.send:
        print(json.dumps({"provider":args.provider,"mode":"dry_run","image_sizes":[before_size,after_size],
                          "questions":list(QUESTIONS),"payload_bytes":len(body),"requests":0}))
        return
    key=os.environ.get(env,"")
    if not key:
        raise SystemExit(f"{env} is not configured; no request made.")
    start=time.monotonic()
    req=request.Request(url,data=body,method="POST",headers={"Content-Type":"application/json",
            "Authorization":f"Bearer {key}"})
    try:
        with request.build_opener(RefuseRedirect).open(req,timeout=15) as res:
            data = res.read(256_001)
    except error.HTTPError as exc:
        raise SystemExit(f"Provider HTTP {exc.code}; no automatic retry.") from None
    if len(data)>256_000:raise SystemExit("Response too large")
    print(json.dumps({"provider":args.provider,"latency_s":round(time.monotonic()-start,3),
                      "response":json.loads(data)},ensure_ascii=False))

if __name__=="__main__":
    main()
