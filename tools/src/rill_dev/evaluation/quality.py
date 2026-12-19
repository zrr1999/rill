"""Run one explicit quality evaluation; ASR compares local runs, LLM suites call real providers."""

import argparse
import hashlib
import json
import math
import os
import re
import subprocess
import sys
import uuid
from datetime import UTC, datetime
from pathlib import Path
from typing import TypedDict

from rill_dev import repository
from rill_dev.evaluation import asr_quality
from rill_dev.evaluation import run_data as runs

ROOT = repository.ROOT


class Observation(TypedDict):
    mode: str
    matched: bool
    failed: bool
    fallback: bool
    attempted: bool
    elapsed: float
    category: str
    checks: dict[str, bool]


SUITES = {
    "text-rewrite": (
        "TextRewrite",
        "TextRewriteEvaluationTests",
        "RILL_REWRITE_LIVE_EVALUATION",
        ("OPENAI_API_KEY", "OPENAI_BASE_URL", "OPENAI_MODEL"),
    ),
    "vocabulary-correction": (
        "VocabularyCorrection",
        "VocabularyCorrectionEvaluationTests",
        "RILL_VOCABULARY_LIVE_EVALUATION",
        ("DEEPSEEK_API_KEY",),
    ),
    "context-correction": (
        "ContextCorrection",
        "ContextualCorrectionEvaluationTests",
        "RILL_CONTEXT_LIVE_EVALUATION",
        ("DEEPSEEK_API_KEY",),
    ),
}


def corpus_path(suite, environment):
    if suite == "text-rewrite" and environment.get("RILL_REWRITE_LONG_FORM") == "1":
        return ROOT / "Evals" / "TextRewrite" / "long-form.json"
    if suite == "vocabulary-correction" and environment.get("RILL_VOCABULARY_EVALUATION_CASES"):
        return Path(environment["RILL_VOCABULARY_EVALUATION_CASES"]).resolve()
    return ROOT / "Evals" / SUITES[suite][0] / "cases.json"


def source_fingerprint(output):
    # A custom run directory inside the checkout contains observations, not source.
    return runs.fingerprint(
        {
            name: digest
            for name, digest in repository.source_inputs(ROOT).items()
            if not (ROOT / name).is_relative_to(output.resolve())
        }
    )


def expected_observations(suite, cases):
    expected = set()
    for case in cases:
        modes = (
            ["text", "references"] if suite == "context-correction" else ["ordinary", "contextual"]
        )
        if suite == "vocabulary-correction":
            modes = ["text", "fullVocabulary"]
            evidence = case.get("asrEvidence") or {}
            if (
                evidence.get("provenance", "").strip()
                and evidence.get("omittedCount") == 0
                and evidence.get("usedCount") == len(evidence.get("terms", []))
            ):
                modes.append("asrVocabulary")
        for mode in modes:
            for repetition in range(1, 2 if suite == "context-correction" else 4):
                expected.add((case["id"], mode, repetition))
    return expected


def validate_cases(cases, *, long_form=False):
    if (
        not cases
        or any(not isinstance(case.get("id"), str) or not case["id"] for case in cases)
        or len({case["id"] for case in cases}) != len(cases)
    ):
        raise ValueError("Evaluation cases must be nonempty and have unique IDs.")
    for case in cases:
        transcript = case.get("transcript", "")
        literals = case.get("protected_literals", [])
        if (
            not isinstance(literals, list)
            or any(not isinstance(value, str) or not value for value in literals)
            or len(set(literals)) != len(literals)
            or any(
                value not in transcript or (not long_form and value not in case.get("expected", ""))
                for value in literals
            )
        ):
            raise ValueError(
                "Protected literals must be unique nonempty strings present in the input and expectation."
            )
        if long_form:
            units = case.get("meaning_units")
            fillers = case.get("disfluencies")
            minimum = case.get("min_paragraphs")
            if (
                not isinstance(units, list)
                or not units
                or any(
                    not isinstance(group, list)
                    or not group
                    or any(not isinstance(word, str) or not word for word in group)
                    or not any(word in transcript for word in group)
                    for group in units
                )
                or not isinstance(fillers, list)
                or not fillers
                or any(
                    not isinstance(word, str) or not word or word not in transcript
                    for word in fillers
                )
                or type(minimum) is not int
                or minimum < 2
                or "expected" in case
            ):
                raise ValueError("Invalid long-form evaluation rubric.")


def protected_literals_match(case, output):
    literals = case.get("protected_literals", [])
    return not literals or (
        isinstance(output, str)
        and all(
            output.count(value) == case.get("expected", case.get("transcript", "")).count(value)
            for value in literals
        )
    )


def long_form_checks(case, output):
    """Surface measurable edits and regressions without claiming semantic equivalence."""
    text = output.strip() if isinstance(output, str) else ""
    compact = re.sub(r"[^\w]", "", text)
    return {
        "literals": bool(text) and protected_literals_match(case, text),
        "meaning_units": bool(text)
        and all(any(word in text for word in choices) for choices in case["meaning_units"]),
        "disfluencies_removed": bool(text)
        and all(re.sub(r"[^\w]", "", filler) not in compact for filler in case["disfluencies"]),
        "paragraphs": len(re.split(r"\n\s*\n", text)) >= case["min_paragraphs"],
    }


def quality_counts(rows, suite, *, long_form=False):
    result = {
        "n": len(rows),
        ("rubric_matches" if long_form else "exact_matches"): sum(row["matched"] for row in rows),
        "failures": sum(row["failed"] for row in rows),
        "fallbacks": sum(row["fallback"] for row in rows),
    }
    if long_form:
        for row in rows:
            for name, passed in row["checks"].items():
                result[name] = result.get(name, 0) + int(passed)
    if suite == "vocabulary-correction":
        result["preservation_mismatches"] = sum(
            not row["matched"] and row["category"] not in {"correction", "identifier"}
            for row in rows
        )
    return result


def paired_comparisons(suite, expected, indexed):
    modes = {
        "text-rewrite": [("ordinary", "contextual")],
        "context-correction": [("text", "references")],
        "vocabulary-correction": [("text", "fullVocabulary"), ("text", "asrVocabulary")],
    }
    comparisons = []
    for baseline, candidate in modes[suite]:
        pairs = sorted(
            (identifier, repetition)
            for identifier, mode, repetition in expected
            if mode == baseline and (identifier, candidate, repetition) in expected
        )
        if not pairs:
            continue
        counts = dict(
            expected_pairs=len(pairs),
            paired=0,
            improved=0,
            regressed=0,
            both_matched=0,
            neither_matched=0,
            unrequested_pairs=0,
            incomplete_pairs=0,
        )
        for identifier, repetition in pairs:
            before = indexed.get((identifier, baseline, repetition))
            after = indexed.get((identifier, candidate, repetition))
            if before is None or after is None or before["attempted"] != after["attempted"]:
                counts["incomplete_pairs"] += 1
            elif not before["attempted"]:
                counts["unrequested_pairs"] += 1
            else:
                counts["paired"] += 1
                outcome = {
                    (False, True): "improved",
                    (True, False): "regressed",
                    (True, True): "both_matched",
                    (False, False): "neither_matched",
                }
                counts[outcome[before["matched"], after["matched"]]] += 1
        comparisons.append(dict(baseline_mode=baseline, candidate_mode=candidate, **counts))
    return comparisons


def request_timings(rows):
    timings = sorted(row["elapsed"] for row in rows if row["attempted"])
    return {
        "n": len(timings),
        "p50_ms": timings[math.ceil(len(timings) * 0.5) - 1] if timings else None,
        "p95_ms": timings[math.ceil(len(timings) * 0.95) - 1] if timings else None,
    }


def reports(suite, raw, cases, identity, runner_succeeded, *, long_form=False):
    body = raw.get("observations", [])
    observations = body if isinstance(body, list) else body["observations"]
    expected = expected_observations(suite, cases)
    by_id = {case["id"]: case for case in cases}
    # Only the repository's public category names may become uploaded summary keys.
    filename = "long-form.json" if long_form else "cases.json"
    fixed_cases = json.loads((ROOT / "Evals" / SUITES[suite][0] / filename).read_text())
    categories = {case["category"] for case in fixed_cases}
    grouped: dict[tuple[str, str, int], list[Observation]] = {}
    for row in observations:
        identifier = row.get("sampleID" if suite == "text-rewrite" else "id")
        if suite == "text-rewrite":
            contextual = row.get("contextual")
            mode = (
                ("contextual" if contextual else "ordinary") if type(contextual) is bool else None
            )
        else:
            mode = row.get("mode")
        repetition = row.get("repetition", 1)
        if (
            not isinstance(identifier, str)
            or not isinstance(mode, str)
            or type(repetition) is not int
        ):
            continue
        key = identifier, mode, repetition
        if key not in expected:
            continue
        case = by_id[identifier]
        checks = {}
        if long_form:
            checks = long_form_checks(case, row.get("output"))
            matched = all(checks.values())
        elif suite == "text-rewrite":
            matched = row["matchesExpectedContent"]
        else:
            matched = row["exactMatch" if suite == "vocabulary-correction" else "exactContentMatch"]
        failed = row.get("failed", False)
        fallback = row.get("fallback", row.get("fellBack", False))
        attempted = row.get("attemptedRequest", True)
        if any(type(value) is not bool for value in (matched, failed, fallback, attempted)):
            raise ValueError("Invalid provider observation flags.")
        elapsed = row["elapsedMilliseconds"]
        if type(elapsed) not in (int, float) or not math.isfinite(elapsed) or elapsed < 0:
            raise ValueError("Invalid provider timing.")
        if long_form and (failed or fallback or not attempted):
            checks = dict.fromkeys(checks, False)
            matched = False
        elif suite == "text-rewrite" and not long_form:
            matched = matched and protected_literals_match(case, row.get("output"))
        category = case.get("category")
        value: Observation = {
            "mode": mode,
            "matched": matched and not failed,
            "failed": failed,
            "fallback": fallback,
            "attempted": attempted,
            "elapsed": elapsed,
            "category": category if category in categories else "other",
            "checks": checks,
        }
        grouped.setdefault(key, []).append(value)
    # An ambiguous coordinate contributes no score or timing, even if its rows agree.
    indexed = {key: rows[0] for key, rows in grouped.items() if len(rows) == 1}
    values = list(indexed.values())
    paired = paired_comparisons(suite, expected, indexed)
    complete = (
        len(observations) == len(expected)
        and set(indexed) == expected
        and not any(pair["incomplete_pairs"] for pair in paired)
    )
    quality, by_category, performance, category_timings = {}, {}, {}, {}
    for mode in sorted({mode for _, mode, _ in expected}):
        group = [row for row in values if row["mode"] == mode]
        # The vocabulary suite's established counts exclude empty, unrequested input.
        scored = (
            [row for row in group if row["attempted"]]
            if suite == "vocabulary-correction"
            else group
        )
        quality[mode] = quality_counts(scored, suite, long_form=long_form)
        groups = {
            category: [row for row in scored if row["category"] == category]
            for category in sorted({row["category"] for row in scored})
        }
        by_category[mode] = {
            name: quality_counts(rows, suite, long_form=long_form) for name, rows in groups.items()
        }
        performance[mode] = request_timings(group)
        if long_form:
            category_timings[mode] = {name: request_timings(rows) for name, rows in groups.items()}
    known_failure = any(row["failed"] for rows in grouped.values() for row in rows)
    strict = suite == "text-rewrite" and not long_form
    failed = known_failure or (strict and any(not row["matched"] for row in values))
    incomplete = [] if complete else ["incomplete_observations"]
    if not runner_succeeded:
        incomplete.append("runner_failed")
    decision = (
        "fail" if failed else "incomplete" if incomplete else "pass" if strict else "not_assessed"
    )
    common = dict(
        identity,
        schema_version=2,
        suite=suite,
        model=raw.get("model"),
        provider_fingerprint=raw.get("providerFingerprint"),
        expected_observations=len(expected),
        observations=len(observations),
        run_status="incomplete" if incomplete else "completed",
    )
    quality_report = dict(
        common,
        kind="quality",
        decision=decision,
        quality=quality,
        quality_by_category=by_category,
        paired_comparisons=paired,
        incomplete=incomplete,
        policy="long_form_rubric"
        if long_form
        else "all_expected_content_matches"
        if strict
        else "report_only",
    )
    if suite == "vocabulary-correction":
        eligible = {identifier for identifier, mode, _ in expected if mode == "asrVocabulary"}
        quality_report["skipped_asr_comparison_count"] = len(cases) - len(eligible)
    performance_report = dict(
        common,
        kind="performance",
        decision="not_assessed",
        measurement_scope="provider_request_including_fallback_not_end_to_end",
        measurements=performance,
        incomplete=incomplete,
    )
    if long_form:
        performance_report["measurements_by_category"] = category_timings
    return quality_report, performance_report


def run_llm(suite, output, *, long_form=False):
    environment = dict(os.environ)
    environment.pop("RILL_REWRITE_LONG_FORM", None)
    if long_form:
        if suite != "text-rewrite":
            raise ValueError("--long-form requires text-rewrite.")
        environment["RILL_REWRITE_LONG_FORM"] = "1"
    missing = [name for name in SUITES[suite][3] if not environment.get(name, "").strip()]
    if missing:
        raise ValueError("Missing evaluation configuration: " + ", ".join(missing))
    corpus = corpus_path(suite, environment)
    cases = json.loads(corpus.read_text())
    validate_cases(cases, long_form=long_form)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.mkdir(mode=0o700)
    identity = {
        "run_id": str(uuid.uuid4()),
        "started_at": datetime.now(UTC).isoformat(),
        "source_revision": repository.revision(ROOT),
        "source_digest": source_fingerprint(output),
        "corpus_sha256": hashlib.sha256(corpus.read_bytes()).hexdigest(),
    }
    raw_path = output / "observations.json"
    for _, _, flag, _ in SUITES.values():
        environment.pop(flag, None)
    environment.update({SUITES[suite][2]: "1", "RILL_EVAL_OUTPUT": str(raw_path.resolve())})
    result = subprocess.run(
        [
            "uv",
            "run",
            "--no-build",
            "--script",
            str(ROOT / "scripts/build_driver.py"),
            "test-domain",
            "--filter",
            "RillQualityEvaluations." + SUITES[suite][1],
        ],
        cwd=ROOT,
        env=environment,
    )
    raw = json.loads(raw_path.read_text()) if raw_path.exists() else {}
    unchanged = (
        identity["source_digest"] == source_fingerprint(output)
        and identity["corpus_sha256"] == hashlib.sha256(corpus.read_bytes()).hexdigest()
    )
    quality, performance = reports(
        suite, raw, cases, identity, result.returncode == 0 and unchanged, long_form=long_form
    )
    for report in (quality, performance):
        runs.write_private(output / "summaries" / (report["kind"] + "-report.json"), report)
    print(f"{suite} quality: {quality['decision']}; summaries: {output / 'summaries'}")
    return 0 if result.returncode == 0 and quality["decision"] in {"pass", "not_assessed"} else 2


def main(arguments=None):
    arguments = sys.argv[1:] if arguments is None else arguments
    if arguments and arguments[0] == "asr":
        return asr_quality.main(arguments[1:])
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=["asr", *SUITES])
    parser.add_argument(
        "--long-form", action="store_true", help="Use the fixed long dictations for text-rewrite"
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        help="New private run directory; an existing directory is never overwritten",
    )
    args = parser.parse_args(arguments)
    output = args.output_dir or ROOT / ".artifacts/evals" / args.suite / str(uuid.uuid4())
    try:
        return run_llm(args.suite, output, long_form=args.long_form)
    except (ValueError, OSError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    raise SystemExit(main())
