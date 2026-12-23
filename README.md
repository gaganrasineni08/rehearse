<div align="center">

# Rehearse

**Run any command on a copy of your folder first. Keep what works, throw away what doesn't.**

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-native-F05138?logo=swift&logoColor=white)
![Dependencies](https://img.shields.io/badge/dependencies-none-2ea44f)
[![Tests](https://github.com/gaganrasineni08/rehearse/actions/workflows/ci.yml/badge.svg)](https://github.com/gaganrasineni08/rehearse/actions/workflows/ci.yml)

<img src="docs/demo.svg" width="860" alt="Rehearse runs an upgrade script. It lists six changed files, warns that git can't restore notes.txt, shows a blocked write to the shell profile, and finds that src/price.js broke the tests while the other five changes pass.">

</div>

An install script, a codemod, a cleanup one-liner, an AI agent: you find out what they do by letting them do it. Put `rehearse` in front and they run on an instant copy instead. You see what would change, then decide.

```bash
rehearse ./cleanup.sh
```

## It finds what broke, and saves the rest

A command changes 14 files and now your tests fail. Normally you undo everything or hunt by hand. Give Rehearse your test command:

```bash
rehearse --check "npm test" ./upgrade.sh
```

It runs your tests before and after. If they break, it tries combinations of the changes on fresh copies until it knows which ones to leave out, then offers to keep the rest. That exact combination has been run and has passed, so it isn't a guess.

## It tells you what matters

- **Work git can't bring back.** Deleted or overwritten files you never committed, and `.env` files.
- **Attempts outside the folder.** Writes to places like `~/.zshrc` are blocked and listed.
- **Quiet changes.** New git hooks, which run by themselves later, and edited git settings.
- **Going online.** Which programs used the network.

Kept something you regret? `rehearse undo` reverses it. If you've edited those files since, it stops instead of overwriting your work.

## Install

```bash
git clone https://github.com/gaganrasineni08/rehearse.git && cd rehearse && ./install.sh
```

This builds it on your Mac in a few seconds and puts it in `~/.local/bin`. You need Apple's free Command Line Tools, but not Xcode.

To remove it, delete `~/.local/bin/rehearse` and the `~/.rehearse` folder, which holds waiting rehearsals and undo history.

## Use

```bash
rehearse npm install some-package
rehearse -c 'rm *.log && make clean'
curl -fsSL https://example.com/install.sh | rehearse sh
```

| Before the command | |
|---|---|
| `--check 'TEST'` | Run this before and after, and find what broke it |
| `--offline` | Block the network, except this Mac itself |
| `--no-secrets` | Hide SSH keys, cloud logins, browser data and secret-looking environment variables |
| `--allow PATH` | Let the command really change a place outside the folder |
| `--later` | Don't ask now; decide afterwards |
| `--json` | Print the result for another program to read |

| Afterwards | |
|---|---|
| `rehearse list` | What's waiting, and what you kept |
| `rehearse show` / `rehearse diff` | The result again, or line by line |
| `rehearse keep` | Keep it all. `--safe` leaves out what broke the check, `--only PATH` picks one file or folder |
| `rehearse discard` | Throw it away |
| `rehearse undo` | Reverse one of the last 10 results you kept |

Inside a git project, Rehearse copies the whole project. Anywhere else, it copies the current folder.

## Know its limits

> [!IMPORTANT]
> Rehearse protects you from mistakes. It is not a safe way to run software you believe is malicious.

- **The network is real.** An upload, a `git push` or a call to a live database really happens. Use `--offline` if that worries you.
- **Commands can read your files** unless you add `--no-secrets`, which covers common places, not every one.
- **Only the folder is rehearsed.** Commands meant to change the rest of your Mac, such as `brew install`, are blocked. So are `sudo`, Docker and opening apps.
- **AI agents save their own state** in your home folder, so they need something like `--allow ~/.claude`. Running a full agent session this way hasn't been tested yet.
- **The check has to be reliable.** If your tests sometimes fail by chance, the wrong change can get the blame. The search stops after 60 tries or 5 minutes and tells you if it didn't finish.
- **Built and tested on macOS 27** with Apple silicon. It relies on `sandbox-exec`, which Apple calls deprecated but still ships.

## How it works

1. The folder is copied with APFS clones, which share storage until something changes. A 50,000-file folder took about 3 seconds from start to result.
2. The command runs in a macOS sandbox that can only write to the copy. Paths that point at the real folder are redirected.
3. The copy is compared with the original. File change times that programs can't fake catch edits that try to look untouched.
4. Keeping replaces files one at a time and saves the originals. If a step fails, everything goes back.

The search is [delta debugging](https://en.wikipedia.org/wiki/Delta_debugging), a technique from 1999, used here to rescue the good part of a result.

Related tools worth knowing: [try](https://github.com/binpash/try) does rehearsals on Linux, and [AgentFS](https://github.com/tursodatabase/agentfs) gives AI agents a separate layer over your files.

## Develop

```bash
./build.sh && ./test.sh
```

The tests keep to a temporary folder. They include 150 rounds of random edits that must keep and undo exactly.

## License

[MIT](LICENSE)
