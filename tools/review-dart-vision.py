#!/usr/bin/env python3
"""Opt-in visual reviewer for local score-box or dart-tip hypotheses.

Inputs must be reviewed close-ups, not original camera frames. Annotate candidate
IDs A-D on the supplied evidence so that they match the local candidate JSON.
Outputs are suggestions only. Running without --send or --fixture is a dry run.
"""
import argparse
import json
import os
import runpy
import time
from pathlib import Path
from urllib import error, request

_base = runpy.run_path(str(Path(__file__).with_name("probe-decision-review.py")))
PROVIDERS = _base["PROVIDERS"]
load_crop = _base["load_crop"]
RefuseRedirect = _base["RefuseRedirect"]
IDS = ("a", "b", "c", "d")
ABSTAIN = "none"
TASK = {
    "score-box": "Choose the labelled rectangle that surrounds all of the main cumulative score digits "
                 "with a small margin and excludes all other UI. Do not read out or change any score.",
    "impact": "Treat the first image as before the throw and the second as after. Choose the labelled "
              "point on the newly arrived dart where it enters the board. Ignore prior darts and "
              "do not choose a flight, shaft, shadow, or score label.",
}
LIMIT = 256_000


def candidates(obj, mode):
    n = 4 if mode == "score-box" else 2
    if not isinstance(obj, dict) or not 1 <= len(obj) <= len(IDS):
        raise ValueError("provide 1 to 4 candidates")
    out = {}
    for key, pos in obj.items():
        if key not in IDS or not isinstance(pos, list) or len(pos) != n or any(
            type(p) not in (int, float) or not 0 <= p <= 1 for p in pos
        ):
            raise ValueError("invalid candidate ID or normalized geometry")
        if n == 4 and (pos[2] - pos[0] < 0.02 or pos[3] - pos[1] < 0.02):
            raise ValueError("score box must have positive width and height")
        out[key] = pos
    return out


def body(provider, mode, urls, ids):
    rules = (TASK[mode] + " Use only the visual evidence. The coloured overlays are proposed IDs, "
             "not evidence. Choose none if the target is not clearly identifiable, if several "
             "candidates are plausible, or if none is correct.")
    options = {key: f"The candidate labelled {key.upper()}." for key in ids}
    options[ABSTAIN] = "No sufficiently clear candidate."
    if provider == "jev":
        return {"state": [rules, *({"type":"image_url","image_url":{"url":u}} for u in urls)],
                "questions": {"candidate": {"type":"choice","instructions":rules,"criteria":options}}}
    return {"model":"gpt-6-luna","input":[{"role":"user","content":[
            {"type":"input_text","text":rules},
            *({"type":"input_image","image_url":u} for u in urls)]}],
            "questions":[{"type":"choice","name":"candidate","instructions":rules,
                          "choices":[{"value":k,"description":v} for k,v in options.items()]}]}


def resolve(provider, reply, local):
    answers = reply.get("answers") if isinstance(reply, dict) else None
    if provider == "jev":
        answer = answers.get("candidate") if isinstance(answers, dict) else None
    else:
        matches = [a for a in answers if isinstance(a, dict) and a.get("name") == "candidate"] if isinstance(answers, list) else []
        answer = matches[0] if len(matches) == 1 else None
    if not isinstance(answer, dict) or answer.get("type") != "choice":
        return {"status":"hold","reason":"no_valid_choice"}
    selected = answer.get("choice")
    if not isinstance(selected, str) or selected not in local:
        return {"status":"hold","reason":"not_a_clear_candidate"}
    confidence = answer.get("confidence")
    if type(confidence) not in (int, float) or not 0.85 <= confidence <= 1:
        return {"status":"hold","reason":"low_confidence"}
    return {"status":"proposed","candidate":selected,"geometry":local[selected],"requires_local_review":True}


def read_json(path):
    with path.open("rb") as f:
        raw = f.read(LIMIT + 1)
    if len(raw) > LIMIT:
        raise ValueError("JSON input too large")
    return json.loads(raw)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--provider",choices=tuple(PROVIDERS),required=True)
    p.add_argument("--mode",choices=tuple(TASK),required=True)
    p.add_argument("--candidates",type=Path,required=True)
    p.add_argument("images",type=Path,nargs="+")
    g = p.add_mutually_exclusive_group()
    g.add_argument("--fixture",type=Path,help="read a mocked response instead of calling an API")
    g.add_argument("--send",action="store_true",help="send one billable request using the reviewed crops only")
    args = p.parse_args()
    try:
        local = candidates(read_json(args.candidates),args.mode)
        if len(args.images) != (1 if args.mode == "score-box" else 2):
            raise ValueError("score-box requires one crop; impact requires before and after crops")
        imgs = [load_crop(path) for path in args.images]
        if args.mode == "impact" and imgs[0][1] != imgs[1][1]:
            raise ValueError("impact crops must use the same pixel grid")
        data = json.dumps(body(args.provider,args.mode,[u for u,_ in imgs],local)).encode()
        if len(data) > 4_000_000:
            raise ValueError("combined request exceeds 4 MB")
        if args.fixture:
            result = {**resolve(args.provider,read_json(args.fixture),local),"requests":0,"mode":"fixture"}
        elif not args.send:
            result = {"status":"dry_run","requests":0,"candidate_count":len(local),"payload_bytes":len(data)}
        else:
            url,env = PROVIDERS[args.provider]
            key = os.environ.get(env)
            if not key:
                raise ValueError(f"{env} is not configured; no request made")
            req = request.Request(url, data=data, method="POST",
                                  headers={"Content-Type":"application/json","Authorization":f"Bearer {key}"})
            start = time.monotonic()
            with request.build_opener(RefuseRedirect).open(req,timeout=7) as response:
                raw = response.read(LIMIT + 1)
            if len(raw) > LIMIT:
                raise ValueError("provider response too large")
            result = {**resolve(args.provider,json.loads(raw),local),"requests":1,"latency_s":round(time.monotonic()-start,3)}
        print(json.dumps(result))
    except error.HTTPError as exc:
        raise SystemExit(f"Provider HTTP {exc.code}; no automatic retry.") from None
    except (error.URLError, TimeoutError):
        raise SystemExit("Provider unavailable or timed out; no automatic retry.") from None
    except (OSError, ValueError) as exc:
        raise SystemExit(str(exc)) from None


if __name__ == "__main__":
    main()
