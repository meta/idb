# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is licensed under the MIT license found in the
# LICENSE file in the root directory of this source tree.

"""Answer questions about `TestPlan.json` for `build.sh test` and the CI matrix.

The plan is generated from the Buck graph beside `project.yml`, so a new test
target reaches both without either naming it. Runs on the system `python3`
`build.sh` finds, so it keeps to syntax that macOS's 3.9 accepts.
"""

from __future__ import annotations

import argparse
import json
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path

DEFAULT_PLAN = Path("TestPlan.json")
# The generated spec's project, where every test target runs unless the plan names another.
DEFAULT_PROJECT = "FBSimulatorControl.xcodeproj"
# Where every test target runs unless the plan names another platform.
DEFAULT_PLATFORM = "macOS"

# The GitHub-hosted runner each runner class in the plan runs on, for each Xcode the CI builds with.
# Xcode 26, the oldest Xcode idb builds with, is the default.
RUNNER_LABELS: Mapping[str, Mapping[str, str]] = {
    "26": {"standard": "macos-26", "large": "macos-26-xlarge"},
    "27": {"standard": "xcode-27", "large": "xcode-27-xlarge"},
}
DEFAULT_XCODE = "26"
# The build.sh steps that generate the gRPC sources, so a job that runs one needs
# protoc and the codegen plugins the companion build uses.
CODEGEN_PREREQUISITES: frozenset[str] = frozenset({"companion_tests"})


@dataclass(frozen=True)
class TestTarget:
    name: str
    booted_simulator: bool
    prerequisites: tuple[str, ...]
    runner: str
    project: str = DEFAULT_PROJECT
    # Where the bundle runs: the host Mac unless the plan names a simulator platform.
    platform: str = DEFAULT_PLATFORM


@dataclass(frozen=True)
class TestPlan:
    schemes: Mapping[str, tuple[str, ...]]
    test_targets: Mapping[str, TestTarget]

    @classmethod
    def load(cls, path: Path) -> TestPlan:
        document = json.loads(path.read_text())
        return cls(
            schemes={
                name: tuple(targets) for name, targets in document["schemes"].items()
            },
            test_targets={
                name: TestTarget(
                    name=name,
                    booted_simulator=fields["bootedSimulator"],
                    prerequisites=tuple(fields["prerequisites"]),
                    runner=fields["runner"],
                    project=fields.get("project", DEFAULT_PROJECT),
                    platform=fields.get("platform", DEFAULT_PLATFORM),
                )
                for name, fields in document["testTargets"].items()
            },
        )

    def prerequisites(self, scheme: str) -> list[str]:
        """The `build.sh` steps the scheme's bundles need run first, each once."""
        return sorted(
            {
                step
                for target in self.schemes[scheme]
                for step in self.test_targets[target].prerequisites
            }
        )

    def project(self, scheme: str) -> str:
        """The Xcode project the scheme's bundles are in, which has to be one project."""
        projects = {
            self.test_targets[target].project for target in self.schemes[scheme]
        }
        if len(projects) != 1:
            raise ValueError(f"{scheme} spans several projects: {sorted(projects)}")
        return projects.pop()

    def platform(self, scheme: str) -> str:
        """The platform the scheme's bundles run on, which has to be one platform."""
        platforms = {
            self.test_targets[target].platform for target in self.schemes[scheme]
        }
        if len(platforms) != 1:
            raise ValueError(f"{scheme} spans several platforms: {sorted(platforms)}")
        return platforms.pop()

    def display_name(self, target: str) -> str:
        """The framework a test target tests, then its suite when it has one.

        The framework is the longest scheme name the target's name starts with, so
        `FBSimulatorControlSmokeTests` reads as `FBSimulatorControl Smoke`; a target
        no framework scheme prefixes is named for itself.
        """
        base = target[: -len("Tests")] if target.endswith("Tests") else target
        frameworks = [
            scheme
            for scheme in self.schemes
            if scheme not in self.test_targets and base.startswith(scheme)
        ]
        if not frameworks:
            return base
        framework = max(frameworks, key=len)
        suite = base[len(framework) :]
        return f"{framework} {suite}" if suite else framework

    def matrix(
        self, xcode: str = DEFAULT_XCODE, only: Sequence[str] = ()
    ) -> list[dict[str, object]]:
        """One CI job per test target, each run through its own scheme, on runners with `xcode`.

        With `only`, the matrix holds just those test targets.
        """
        unknown = sorted(set(only) - set(self.test_targets))
        if unknown:
            raise ValueError(f"not test targets in the plan: {unknown}")
        targets = [
            target
            for target in sorted(self.test_targets.values(), key=lambda t: t.name)
            if not only or target.name in only
        ]
        labels = RUNNER_LABELS[xcode]
        return [
            {
                "name": self.display_name(target.name),
                "target": target.name,
                "bootedSimulator": target.booted_simulator,
                "codegen": bool(
                    CODEGEN_PREREQUISITES.intersection(target.prerequisites)
                ),
                "runsOn": labels[target.runner],
            }
            for target in targets
        ]


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plan", type=Path, default=DEFAULT_PLAN)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("schemes", help="every scheme build.sh test accepts")
    commands.add_parser("test-targets", help="every test target, as test_all runs them")
    matrix = commands.add_parser(
        "matrix", help="the CI job matrix, as GitHub Actions output"
    )
    matrix.add_argument(
        "--xcode",
        choices=sorted(RUNNER_LABELS),
        default=DEFAULT_XCODE,
        help="the major version of Xcode the jobs build with",
    )
    matrix.add_argument(
        "--only",
        action="append",
        default=[],
        metavar="TEST_TARGET",
        help="include only this test target; may be repeated",
    )
    prerequisites = commands.add_parser(
        "prerequisites",
        help="the build.sh steps that build what the scheme's bundles copy",
    )
    prerequisites.add_argument("scheme")
    project = commands.add_parser(
        "project", help="the Xcode project the scheme runs from"
    )
    project.add_argument("scheme")
    platform = commands.add_parser(
        "platform", help="the platform the scheme's bundles run on"
    )
    platform.add_argument("scheme")
    arguments = parser.parse_args(argv)
    plan = TestPlan.load(arguments.plan)
    if arguments.command == "schemes":
        print("\n".join(sorted(plan.schemes)))
    elif arguments.command == "test-targets":
        print("\n".join(sorted(plan.test_targets)))
    elif arguments.command == "matrix":
        try:
            targets = plan.matrix(arguments.xcode, arguments.only)
        except ValueError as error:
            parser.error(str(error))
        print(f"targets={json.dumps(targets)}")
    elif arguments.scheme not in plan.schemes:
        parser.error(f"unknown scheme: {arguments.scheme}")
    elif arguments.command == "project":
        print(plan.project(arguments.scheme))
    elif arguments.command == "platform":
        print(plan.platform(arguments.scheme))
    else:
        print("\n".join(plan.prerequisites(arguments.scheme)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
