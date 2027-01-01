# Sesh's agent list

The agents [Sesh](https://sesh.codes) offers in **Add an Agent**: everything in the [ACP Registry](https://agentclientprotocol.com/get-started/registry), and more that speak the [Agent Client Protocol](https://agentclientprotocol.com) but aren't in it.

The list is published several times a day at <https://sesh.codes/agents/list.json>.

## How it works

- The registry's own entries go through as they are. If the registry takes an agent that's here, theirs replaces ours.
- Ours are in `agents/<id>/`: `agent.json` in the registry's format, `sesh.json` with what we know beyond it, and `icon.svg`.
- Several times a day, each agent moves to its newest release that has been out for 2 days.

Most of these entries were written by the people who opened pull requests on the [registry](https://github.com/agentclientprotocol/registry). Each `sesh.json` links to the one it came from. Thank you.

## What an agent needs

`agent-list check` and `agent-list try` decide, for new agents and for every update:

1. **It's from who it says.** Its download is in the GitHub repo or on the website it names. An npm or PyPI package can claim any repo, so the repo or website has to name the package too, or npm has to have verified the build.
2. **It doesn't pass for someone else's.** An agent named for another maker's (`makers.json`) is marked `"community": true`. Sesh labels it **Community build** and asks before installing it.
3. **It's pinned.** An exact version, and a SHA-256 for every build. Sesh refuses a build that doesn't match.
4. **It has been around.** The repo is at least 30 days old, and the version at least 2, so a hijacked release has time to be caught.
5. **It isn't known malware** ([OSV](https://osv.dev)).
6. **It starts.** It's installed and answers ACP's `initialize` in a container with no credentials and no privileges. Agents with no Linux build skip this one.

**Nobody reviews the agents' code.** An agent runs as you, and can read and change your files. Add ones you trust.

## Add an agent

Open a pull request with `agents/<id>/agent.json` ([the registry's format](https://github.com/agentclientprotocol/registry/blob/main/FORMAT.md)) and, if you have one, a monochrome `icon.svg`. Agents waiting on the registry are also looked at here every day, so you may not need to.

To try yours first (Swift 6 and Docker):

```sh
swift run agent-list check <id>
swift run agent-list try <id>
```

## The adapters for Claude and Codex

Claude Code and Codex are built in to Sesh, which runs them through [claude-agent-acp](https://github.com/agentclientprotocol/claude-agent-acp) and [codex-acp](https://github.com/agentclientprotocol/codex-acp). The list names a version of each (`adapters/adapters.json`), so Sesh can move to a newer one without a release of its own.

Every day the newest release that has been out for 2 days, and that npm verified was built in its own repo, plays a session against `baseline`, the one Sesh is known to understand. A stand-in answers for the model, so there's no account and no key. If a field, a tool or a mode is gone, or something has another type, the version waits and an issue says what changed. Otherwise it goes out with the next list.

```sh
swift run agent-list adapters                       # compare the newest with the baseline
swift run agent-list rehearse codex 2.16.1 log.txt  # one of them, keeping what was said
```

`adapters/codex.js` is code Sesh changes in its own copy of codex-acp. A version without it waits too.

Sesh runs Claude Code's adapter from the builds on its GitHub release, so that one's entry also has their SHA-256 (`checksums`), and a release that lacks one for any platform waits.

## Report one

To report an agent that's malicious, broken or not what it says, [open an issue](https://github.com/sesh-codes/agents/issues). For something that shouldn't be public yet, use [a private report](https://github.com/sesh-codes/agents/security/advisories/new). An id in `withdrawn.json` leaves the list at the next publish, the registry's included.

## The signature

`list.json` holds the list as text, and an Ed25519 signature over that text's bytes. The key is in `public-key`; Sesh has a copy built in, and refuses a list it didn't sign or one older than it has. The private half is a secret of this repo's `publish` environment. The job that runs other people's agents can't reach it.

| File | What it's for |
|---|---|
| `makers.json` | Names that belong to someone, with the GitHub owners who may use them |
| `community.json` | The registry's agents that someone other than the maker packaged |
| `refused.json` | Agents a person decided against, and why |
| `withdrawn.json` | Agents taken off the list, and why |

Everything here is under the [Apache License 2.0](LICENSE). The agents have their own licenses.
