# dotfiles

Dotfiles for macOS, managed with [mise](https://mise.jdx.dev).

Requires Xcode Command Line Tools (`xcode-select --install`).

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/hashiiiii/dotfiles/main/bootstrap.sh | sh
```

The default location is `~/workspace/dotfiles`. Restart your terminal after setup.

## Apply changes

```bash
cd ~/workspace/dotfiles && mise bootstrap
```

Edit [`mise.toml`](mise.toml) for links and macOS settings, [`Brewfile`](Brewfile) for packages, and [`.config/mise/config.toml`](.config/mise/config.toml) for runtimes.

## DeepSeek Harness

Run `mise run dsh-sync` from this repository to build the [`shiguredo` branch of `hashiiiii/deepseek-harness`](https://github.com/hashiiiii/deepseek-harness/tree/shiguredo).
A new commit becomes available to `dsh web` and Paseo once its build succeeds.
Running sessions keep their current build until they exit.
The launcher and updater use the shell that ships with macOS; neither requires Python.

To test changes before pushing them, build `~/workspace/deepseek-harness-me` from this repository:

```sh
mise run dsh-dev-sync
```

After the build succeeds, run `dsh-dev web` to open the local checkout's Web UI on port 3081, or choose `DSH (ACP) DEV` when starting a new Paseo agent. Run the task again after editing the source. It builds the working tree without fetching Git commits or changing the build used by `dsh web` or `DSH (ACP)`.

To register DEV on another machine, add `dsh-dev` alongside `dsh` in [Paseo's provider settings](https://paseo.sh/docs/custom-providers.md). Set `extends` to `acp` and `label` to `DSH (ACP) DEV`. For `command`, use the absolute path to `~/.config/dsh/runtime.zsh`, followed by `dev-run` and the same ACP arguments as `dsh`. Run `paseo reload` once after adding the provider. Switching between providers needs no environment variable or reload.

## Agent rules and skills

Run `mise bootstrap` to install rules and skills from the [rules-for-ai](https://github.com/hashiiiii/rules-for-ai) checkout next to dotfiles. Bootstrap clones the repository if missing and leaves an existing checkout as it is. It runs `rules-for-ai.sh install dsh user` when the checkout supports it. With older releases, bootstrap links the same files into `~/.agents/` directly.

DSH reads both the shared instructions and skills. Codex and the Cursor editor also discover the shared skills. Claude Code uses its own plugin or `~/.claude/skills/`.
