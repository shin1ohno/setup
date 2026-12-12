# setup

This repository configures macOS and Linux hosts with mitamae (Ruby) recipes. Cookbooks are in `cookbooks/`, host entry recipes in `pve/`, `linux.rb` and `darwin.rb`.

Run these checks before you finish:

- `bin/lint-cookbooks`
- `ruby bin/build-instructions --check`
- `./bin/mitamae local <recipe> --dry-run`
