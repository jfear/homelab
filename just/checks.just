# Repo-level quality gates. Both run with no real secrets and no network, so
# they are safe locally and (once a remote exists) in CI.

# Unit tests for scripts/ivy_models.py (stdlib unittest, no third-party deps).
[group('Checks')]
[doc('run unit tests for scripts/ivy_models.py')]
test:
    #!/usr/bin/env bash
    set -euo pipefail
    python3 -m unittest discover -s tests -v

# Static consistency checks: registry<->quadlet agreement (unit/port/context),
# inventory placeholder + SSH-key validation, and unresolved Jinja markers in
# rendered quadlets when artifacts/ is present. See scripts/check_repo.py.
[group('Checks')]
[doc('static repo consistency checks (registry, quadlets, inventory)')]
check:
    #!/usr/bin/env bash
    set -euo pipefail
    python3 scripts/check_repo.py
