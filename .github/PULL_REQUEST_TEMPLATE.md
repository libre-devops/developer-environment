<!-- markdownlint-disable first-line-h1 -->
<!-- Thank you for submitting a pull request. Please fill out the template below. -->

## Overview

<!-- A brief description of what this pull request fixes, changes, or adds. -->

## This PR fixes / adds / changes / removes

1. *Replace me*
2. *Replace me*

### Breaking changes

1. *Replace me, or state "None".*

## Testing evidence

<!-- Show that the change works: CI run, local run output, or screenshots as appropriate. -->

## Checklist

- [ ] Checked for duplicate pull requests and issues.
- [ ] Branch is up to date with the latest `main`.
- [ ] `shellcheck -S warning` passes on every changed shell script.
- [ ] Re-running the changed provisioner is still a no-op that exits zero.
- [ ] `./bootstrap.sh verify` runs clean on a provisioned machine.
- [ ] Any new toolchain entry is reflected in every provisioner, not just one.
- [ ] Updated the relevant documentation.
