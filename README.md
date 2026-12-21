# nixpush

A stateless, provider-agnostic notification-dispatch module and CLI for NixOS. The core
module defines named channels, each bound to a provider package, renders them to
`/etc/nixpush/channels.json`, and installs a synchronous `nixpush` CLI. `nixpush send` makes
exactly one delivery attempt and reports the outcome through a three-class exit code
(`0` delivered, `3` permanently rejected, anything else transient). Providers are small
executables that receive one JSON envelope on stdin and classify their own outcome with the
same exit-code split.

Two features are opt-in per channel and leave every other channel unchanged. A channel with
`durable = true` is not delivered inline: `nixpush send` atomically spools the notification
to disk and returns, and a separate one-shot `nixpush flush` invocation drains the spool
oldest-first. A channel with `fallback = "other-channel"` degrades to another channel when
its `secretFile` cannot be read or when its provider hard-rejects. Neither feature runs a
resident daemon.

nixpush is one repository in the `nix*` family. It takes only `nixpkgs` as a flake input,
no sibling `nix*` repository is a flake input here, and no sibling repository in the family
declares nixpush as an input (per the family flake scan). It is consumed directly by a
NixOS configuration or as a standalone CLI package.

## Flake outputs

The flake supports `x86_64-linux` and `aarch64-linux`.

| Output | Value |
|---|---|
| `nixosModules.core` | `modules/default.nix`: the `nixpush.*` option schema, assertions, and the `channels.json` render. Registers no provider. |
| `nixosModules.ntfy-provider` | `modules/providers/ntfy.nix`: the `nixpush.ntfy.*` options and registration of the first-party ntfy provider. |
| `nixosModules.default` | Imports `core` and `ntfy-provider` together. |
| `systemManagerModules.core` | `modules/system-manager/core.nix`: the `nixpush.*` option schema, assertions, and the `channels.json` render, with system-manager host wiring. Registers no provider. |
| `systemManagerModules.ntfy-provider` | `modules/providers/ntfy.nix`: the `nixpush.ntfy.*` options and registration of the first-party ntfy provider. |
| `systemManagerModules.default` | Imports `core` and `ntfy-provider` together (system-manager analogue of `nixosModules.default`). |
| `packages.<system>.nixpush` | The core CLI (`send`, `channels`, `doctor`, `flush`). |
| `packages.<system>.nixpush-provider-ntfy` | The first-party ntfy provider executable. |
| `packages.x86_64-linux.ntfy-release-bin` | The official ntfy release binary (server and client, statically linked), pinned by hash; for a host that has no Nix. |
| `packages.<system>.default` | Same derivation as `packages.<system>.nixpush`. |
| `lib` | `lib/default.nix`; contains `mkSendCommand`, which builds a shell command string for a send. |
| `checks.<system>.eval-tests`, `.modules-evaluate`, `.behavior-proof` | Test outputs, described under [Checks and tests](#checks-and-tests). |
| `formatter.<system>` | `nixfmt-rfc-style`. |

## Quickstart

```nix
# flake.nix (consumer side)
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.nixpush.url = "git+https://git.corbet.ch/corbet-nix/nixpush-corbet-ch.git";

  outputs = { self, nixpkgs, nixpush }: {
    nixosConfigurations.host-a = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        nixpush.nixosModules.default   # core + first-party ntfy provider
        ./configuration.nix
      ];
    };
  };
}
```

```nix
# configuration.nix
nixpush = {
  enable = true;
  defaultChannel = "alerts";

  ntfy = {
    enable = true;
    serverUrl = "https://ntfy.example.org";   # or the public https://ntfy.sh
  };

  channels.alerts = {
    provider = "ntfy";
    settings.topic = "REPLACE_ME_UNGUESSABLE_TOPIC";
    defaultPriority = "high";
    defaultTags = [ "rotating_light" ];
  };

  channels.digest = {
    provider = "ntfy";
    settings.topic = "REPLACE_ME_LOWPRIO_TOPIC";
    defaultPriority = "low";
  };

  # Optional: a protected topic reading its token from a runtime secret
  # file (for example rendered by sops-nix), never embedded in the Nix store.
  channels.paging = {
    provider = "ntfy";
    settings.topic = "REPLACE_ME_PAGE_TOPIC";
    secretFile = "/run/secrets/nixpush-paging.env";  # contains NTFY_TOKEN=...
    defaultPriority = "urgent";
  };
};
```

```console
$ nixpush channels
alerts   -> ntfy
digest   -> ntfy
paging   -> ntfy

$ nixpush doctor
alerts:  ok
digest:  ok
paging:  ok

$ nixpush send --tag disk_full "root filesystem above 90% on host-a"
delivered (http 200)

$ nixpush send --channel digest --priority low --json "nightly backup completed"
{"status":"delivered","http_status":200,"channel":"digest","provider":"ntfy"}

$ echo $?
0
```

Wired into another unit, with retry left to systemd rather than nixpush:

```nix
systemd.services.example-batch-job = {
  serviceConfig = {
    ExecStopPost = "${config.nixpush.lib.mkSendCommand {
      channel = "paging"; priority = "urgent";
    }} 'example-batch-job failed on %H'";
    Restart = "on-failure";
    RestartSec = "30s";
  };
};
```

The same helper is available as the flake output `nixpush.lib.mkSendCommand` without
importing the core module. `mkSendCommand` accepts `channel` (required), `binary`
(default `"nixpush"`), `title`, `priority`, `tags`, `click`, `attach`, `actions`,
`delay`, `timeout`, and `json`; it shell-escapes every value and returns a command string
ending before the message argument.

## Options

### `nixpush` (core module, `modules/default.nix`)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixpush.enable` | bool | `false` | Enable the module: render `/etc/nixpush/channels.json`, create the `nixpush` group, install the CLI, and render the flush units when a channel is durable. |
| `nixpush.package` | package | `pkgs.callPackage ../pkgs/nixpush.nix { }` | CLI package installed system-wide. |
| `nixpush.defaultChannel` | null or str | `null` | Channel used by `nixpush send` when `--channel` is omitted; must name a declared channel (asserted). |
| `nixpush.spoolDir` | str | `"/var/lib/nixpush/spool"` | Root directory for every durable channel's spool, one subdirectory per channel; created only when a channel is durable. |
| `nixpush.flushInterval` | str | `"1m"` | systemd time span for the `nixpush-flush` timer; rendered only when a channel is durable. |
| `nixpush.providers` | attrs of package | `{ }` | Registry of provider name to package; each package must expose `bin/nixpush-provider-<name>`. |
| `nixpush.providerDefaults` | attrs of submodule | `{ }` | Internal registry that provider modules write per-channel defaults into; not meant to be set directly. |
| `nixpush.providerDefaults.<name>.settings` | attrs of str | `{ }` | Internal per-channel `settings` defaults contributed by a provider module. |
| `nixpush.providerDefaults.<name>.secretFile` | null or path | `null` | Internal per-channel `secretFile` default contributed by a provider module. |
| `nixpush.channels` | attrs of submodule | `{ }` | Named delivery targets, each bound to exactly one provider. |
| `nixpush.lib` | raw (read-only) | `import ../lib/default.nix { inherit lib; }` | Nix helpers; currently `mkSendCommand`. |

### `nixpush.channels.<name>` (channel submodule)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixpush.channels.<name>.provider` | str | required, no default | Key into `nixpush.providers`; asserted to exist. |
| `nixpush.channels.<name>.settings` | attrs of str | `{ }` | Provider-specific, non-secret settings, rendered verbatim into `channels.json`; each provider defines its own keys. |
| `nixpush.channels.<name>.secretFile` | null or path | `null` | Runtime-readable `KEY=VALUE` file sourced into the provider's environment for this channel's send only; path is recorded in `channels.json`, contents are never read by Nix. |
| `nixpush.channels.<name>.defaultPriority` | one of `min`, `low`, `default`, `high`, `urgent` | `"default"` | Priority applied when `send` is called without `--priority`. |
| `nixpush.channels.<name>.defaultTags` | list of str | `[ ]` | Tags applied when `send` is called without any `--tag`. |
| `nixpush.channels.<name>.durable` | bool | `false` | Spool sends to disk instead of delivering inline; see [Durable channels](#durable-channels). |
| `nixpush.channels.<name>.fallback` | null or str | `null` | Channel to degrade to on an unreadable secret or a provider hard rejection; must name a declared channel and may not reference itself (asserted). |

Assertions (evaluated when `nixpush.enable` is true): every channel's `provider` exists in
`nixpush.providers`; every `fallback` is non-self and names a declared channel; and
`defaultChannel`, if set, names a declared channel.

### `nixpush.ntfy` (first-party provider, `modules/providers/ntfy.nix`)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixpush.ntfy.enable` | bool | `false` | Register the `ntfy` provider in `nixpush.providers` and contribute its per-channel defaults. |
| `nixpush.ntfy.package` | package | `pkgs.callPackage ../../pkgs/nixpush-provider-ntfy.nix { }` | The `nixpush-provider-ntfy` executable package. |
| `nixpush.ntfy.serverUrl` | str | `"https://ntfy.sh"` | Default server for channels using this provider; a channel can override it with `settings.serverUrl`. |
| `nixpush.ntfy.topic` | null or str | `null` | Default topic; when set it is contributed to every ntfy channel's `settings.topic` as a default. |
| `nixpush.ntfy.tokenFile` | null or path | `null` | Default path to a file containing `NTFY_TOKEN=<bearer token>`; contributed as the channel's `secretFile` default. |

The ntfy module registers `settings.serverUrl`, `settings.topic` (when non-null), and
`secretFile` (from `tokenFile`, when non-null) as defaults for channels with
`provider = "ntfy"`. A channel's own `settings` and `secretFile` take precedence. Because
`settings.topic` is rendered into `/etc/nixpush/channels.json`, the ntfy provider also reads
`NTFY_TOPIC` from the environment sourced from `secretFile` and gives it precedence over
`settings.topic`; `NTFY_TOKEN` is sent as a bearer token. See
[Provider contract](#provider-contract).

## Provider contract

A provider is a package exposing exactly one executable, `bin/nixpush-provider-<name>`,
registered with `nixpush.providers.<name> = <package>;`. Per send, the core CLI execs the
provider once and waits for it.

- stdin: one JSON object with `message` (required) and optional `title`, `priority`, `tags`,
  `click`, `attach`, `actions`, and `delay`.
- environment: `NIXPUSH_PROVIDER_SETTINGS` (JSON copy of the channel's `settings`),
  `NIXPUSH_TIMEOUT_SECONDS`, and any `KEY=VALUE` lines from the channel's `secretFile`.
- exit code: `0` delivered, `3` permanently rejected, anything else transient.
- optional: a `--json` flag emitting a JSON status object, and a `check-settings`
  subcommand that validates settings without a network call.

`pkgs/nixpush-provider-ntfy.nix` is the reference implementation: one `curl` request with
`--max-time "$NIXPUSH_TIMEOUT_SECONDS"`, HTTP 2xx mapped to `0`, HTTP 4xx (except 408 and
429) to `3`, everything else to `1`. `CONTRIBUTING.md` has the full contract.

## CLI reference

```
nixpush send [--channel NAME] [--title TITLE] [--priority min|low|default|high|urgent]
             [--tag TAG]... [--click URL] [--attach URL] [--action LABEL=URL]...
             [--delay DURATION] [--timeout SECONDS] [--json] MESSAGE

nixpush channels [--names-only]

nixpush doctor [--channel NAME]

nixpush flush [--channel NAME] [--json] [--transient-ok]
```

`--channel` is optional only when `nixpush.defaultChannel` is set; omitting both is a
usage error. `MESSAGE` is the only required argument for `send`. Without `--priority` or
`--tag`, the channel's `defaultPriority` and `defaultTags` apply. `--timeout` defaults to
`NIXPUSH_TIMEOUT_SECONDS` (default `15`).

| Command | Behaviour |
|---|---|
| `nixpush send` | Make one delivery attempt, or enqueue the notification and return for a durable channel. |
| `nixpush channels` | Print each channel's name, bound provider, and `durable` / `fallback` annotations; `--names-only` prints names only. |
| `nixpush doctor` | Check that every selected channel's provider executable resolves, its `secretFile` is readable, and the provider's optional `check-settings` succeeds; exits nonzero if any channel fails. A provider without `check-settings` reports FAILED. |
| `nixpush flush` | Drain every durable channel's spool, or the one named by `--channel` (which must be durable), oldest-enqueued-first; `--json` emits per-message JSON; see [Durable channels](#durable-channels). |

Exit codes for `send`: `0` delivered, or queued for a durable channel; `3` permanently
rejected; `2` usage or configuration error from the CLI before a provider ran; anything else
transient or unknown. `flush` exits `0` only if every attempted queue was fully drained,
and nonzero if a message was poisoned or a transient failure left messages queued —
`--transient-ok` makes a transient failure exit `0` while leaving the message spooled.

Environment overrides: `NIXPUSH_CHANNELS_FILE` replaces the default
`/etc/nixpush/channels.json`, `NIXPUSH_SPOOL_DIR` replaces the spool directory read from
`channels.json` (used by the tests), and `NIXPUSH_TIMEOUT_SECONDS` supplies the default
per-send timeout.

## Durable channels

`durable = true` changes the behaviour of one channel only:

- `nixpush send` writes the notification atomically under `<spoolDir>/<channel>/` (a
  temporary file renamed into place) and exits `0` with status `queued`; no provider is
  invoked inline.
- `nixpush flush` reads a channel's entries in filename order, which is enqueue order,
  and attempts real delivery for each. A message rejected with exit `3` is moved to
  `<spoolDir>/<channel>/poison/` and the drain continues; a transient failure stops that
  channel's drain at that entry, leaving it and every later entry spooled in order.
  Channels are drained independently.
- The spool is only ordinary files, so queued messages survive the CLI exiting and a host
  restart.

When at least one channel is durable, the module also renders:

| Unit | Behaviour |
|---|---|
| `nixpush-flush.service` | `Type = "oneshot"`, `ExecStart = "${package}/bin/nixpush flush --transient-ok"`. |
| `nixpush-flush.path` | `PathChanged` on every durable channel's spool directory, triggering `nixpush-flush.service` as soon as an entry appears. |
| `nixpush-flush.timer` | `OnBootSec = "10s"`, `OnActiveSec` and `OnUnitActiveSec` set to `flushInterval`, `Persistent = true`; the backstop for retries and missed ticks. |
| tmpfiles rule | Creates `<spoolDir>` and each durable channel's directory with mode `0700`, owner `root:root`. |

With no durable channel, none of these units or tmpfiles rules are rendered. There is no
size cap or eviction policy on a channel's spool; an outage that never clears grows it.

Example:

```nix
nixpush.channels.paging = {
  provider = "ntfy";
  secretFile = "/run/secrets/nixpush-paging.env";
  defaultPriority = "urgent";
  durable = true;
};

nixpush.flushInterval = "30s";  # default "1m"
```

```console
$ nixpush send --channel paging "disk usage above threshold"
$ echo $?
0

$ ls /var/lib/nixpush/spool/paging/
20261120153045123456-4821-7734.json

$ nixpush flush --channel paging
$ ls /var/lib/nixpush/spool/paging/
(empty -- delivered)
```

## Channel fallback

`fallback = "other-channel"` degrades to another declared channel on exactly two
conditions:

- the channel's `secretFile` is set but unreadable at send time (an unseal failure); the
  primary provider is not invoked;
- the channel's provider exits `3` (a permanent rejection); the primary provider was
  genuinely attempted first.

A transient failure (any other exit code) never triggers the fallback; it is relayed as-is.
The fallback is followed exactly one hop: the fallback channel's own `fallback` is not
chased. `fallback` defaults to `null`, so a channel with an unreadable secret exits `2` and
a hard-rejecting channel exits `3`, with nothing degrading.

With `--json`, a fallback result records provenance, for example:

```json
{"status":"delivered","http_status":200,"channel":"ops-noise","provider":"ntfy","fallbackFrom":"paging","fallbackReason":"unseal"}
```

`fallbackReason` is `unseal` or `reject`. `durable` and `fallback` compose: a flush of a
spooled message applies the same fallback logic as an inline send.

## Checks and tests

`checks.<system>` contains three outputs:

| Check | What it verifies |
|---|---|
| `eval-tests` | Runs `checks/assertions.nix`: evaluates real NixOS configurations and asserts the build fails for a self-referencing `fallback` and for a `fallback` naming an undeclared channel; asserts the build succeeds for a valid fallback reference, an unset fallback, and `durable = true`; asserts a durable channel renders `nixpush-flush` service and timer and a restart-safe trigger (timer with `OnActiveSec`, `OnUnitActiveSec`, `Persistent`, plus a path unit watching the spool and an `ExecStart` containing `flush --transient-ok`); and asserts no durable channel renders no flush service or timer. |
| `modules-evaluate` | Evaluates `examples/host/configuration.nix` together with `nixosModules.default` through `lib.nixosSystem` and writes the composed host's `system.build.toplevel.drvPath` to a text output. |
| `behavior-proof` | A `runCommand` that builds the real CLI from `pkgs/nixpush.nix` and runs it against fake providers with a test `channels.json` inside the build sandbox: unchanged off-path behaviour and exit codes; enqueue-then-flush; oldest-first ordering with an outage that delays without dropping and survives independent flush invocations; poison-message handling; fallback on unseal failure without invoking the primary; fallback after a genuine hard rejection; no fallback on a transient failure; `flush --transient-ok`; fallback as opt-in; and fallback limited to one hop. |

Run the checks with:

```console
$ nix flake check
```

An individual check can be built directly, for example:

```console
$ nix build .#checks.x86_64-linux.behavior-proof
```

The CI configuration selects check sets through `.ci/ccid.toml` and executes them with
`.ci/run-cached.sh` on the pinned ccid runner: the per-push verify job runs `native` and
`list`, and the manually dispatched heavy job runs `all-systems`. The Forgejo Actions
adapters in `.forgejo/workflows/` are generated from that configuration.

## Repository layout

| Path | What |
|---|---|
| `flake.nix` | Flake outputs listed above. |
| `flake.lock` | Pinned `nixpkgs` input. |
| `modules/default.nix` | Core option schema, assertions, `channels.json` render, flush units. |
| `modules/providers/ntfy.nix` | `nixpush.ntfy.*` options and provider registration. |
| `pkgs/nixpush.nix` | Core CLI derivation. |
| `pkgs/nixpush-provider-ntfy.nix` | First-party ntfy provider derivation. |
| `lib/default.nix` | `mkSendCommand` Nix helper. |
| `lib/nixpush.sh` | POSIX-sh `nixpush_send()` helper for scripts. |
| `checks/default.nix` | Assembles the `checks.<system>` outputs. |
| `checks/assertions.nix` | Eval-time assertion tests. |
| `checks/behavior.nix` | Build-level runtime proof of the spool and fallback behaviour. |
| `examples/host/configuration.nix` | Composed example system evaluated by `modules-evaluate`. |
| `docs/` | `index.md`, `faq.md`, `rationale.md`. |
| `CONTRIBUTING.md` | Provider contract and contribution rules. |
| `.ci/` | ccid check selection, job manifest, and cached runner. |
| `.forgejo/workflows/` | Generated Forgejo Actions adapters. |
| `.github/` | Pull request template. |
| `site/`, `wrangler.toml` | Static project page sources and Cloudflare Worker configuration. |
| `LICENSE-MIT`, `LICENSE-APACHE` | `MIT OR Apache-2.0`. |

## Integration with sibling nix* repositories

`flake.nix` declares one input, `nixpkgs`. No sibling `nix*` repository is an input here,
and no sibling repository in the family declares this repository as an input. Integration
happens through the flake outputs above: a consumer imports `nixosModules.default` (or
`core` plus a provider module), registers additional providers in `nixpush.providers`, and
calls the installed CLI or `mkSendCommand`.

## Non-goals

Out of scope for the core repository:

- Querying delivery status after a `send` or `flush` process exits; the exit code and
  stderr are the only signals.
- Deduplication, coalescing, or rate-limiting of repeated sends.
- Fan-out to multiple channels in a single `send`.
- A size limit or eviction policy for a durable channel's spool.

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
