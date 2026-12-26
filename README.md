# vkBasalt_reshade

`run.sh` downloads the ReShade shader repositories listed in `sources_reshade.conf`, merges them into one directory and generates a matching `vkBasalt.conf` for [vkBasalt](https://github.com/martin-kuenzel/vkBasalt).

The config starts with the contents of `vkBasalt.conf.default.head`, followed by an entry for every shader found and its parameters with their default values. Shaders that do not work are [left out](#broken-shaders).

## Requirements

- bash, git, awk, grep, sed, GNU coreutils and findutils
- [martin-kuenzel/vkBasalt](https://github.com/martin-kuenzel/vkBasalt), a fork of [DadSchoorse/vkBasalt](https://github.com/DadSchoorse/vkBasalt), to use the result. Build it from source as described in its [README](https://github.com/martin-kuenzel/vkBasalt#building-from-source). It also contains `vkbasalt-shader-check`, which is needed to [check the shaders](#broken-shaders).

## Usage

```sh
./run.sh
```

Run it again to update the shaders. The result is written to `build/`:

- `build/vkBasalt.conf`: the generated config
- `build/shaders/Merged/`: symlinks to all working shaders and to the textures
- `build/blacklist.txt`: the shaders that were left out, with the reason
- `build/sources.log`: the date and the exact commit of every source, appended for each build

To go back to an earlier state, replace the contents of `sources_reshade.conf` with that build's lines from `build/sources.log` and run `run.sh` again. Blocks marked as incomplete lack the sources that failed.

The build is staged and only replaces the previous one when it is complete.

| Exit code | Meaning |
| --- | --- |
| 0 | success |
| 1 | error, the previous build is untouched |
| 2 | wrong usage |
| 3 | built, but one or more sources failed |

### Using the result

Copy the config, so that the next run of `run.sh` does not overwrite your changes, and start the game:

```sh
mkdir -p ~/.config/vkBasalt
cp build/vkBasalt.conf ~/.config/vkBasalt/vkBasalt.conf
ENABLE_VKBASALT=1 yourgame
```

To use the generated file directly, set `VKBASALT_CONFIG_FILE=/path/to/build/vkBasalt.conf`.

No ReShade shader is active at first, but with the [fork](https://github.com/martin-kuenzel/vkBasalt) all of them can be turned on while the game is running: press the END key and select them in "More effects". There is no need to edit the config. "Save" in the overlay writes the selection to the config file, so it is active at the next start.

You can still list effects in `effects` yourself, separated by colons, for example to set their order. Built-in effects such as `cas` can be mixed in:

```ini
effects = "cas:Vibrance"
```

- The config contains absolute paths into `build/`, so keep that directory even if you copy the config. Run `run.sh` again after moving it.
- Every run regenerates `build/vkBasalt.conf`, including what was saved to it in the overlay. Work on a copy, or put personal defaults such as `effects` into `vkBasalt.conf.default.head`.
- If `effects` in `vkBasalt.conf.default.head` names an effect that does not exist, e.g. because its source could not be fetched, `run.sh` stops with exit code 1 and keeps the previous build. If the effect exists but is [blacklisted](#broken-shaders), you only get a warning.
- A copy does not get the parameters of new shaders, but the overlay still finds the shaders themselves.
- A key set in `vkBasalt.conf.default.head` takes precedence: shader parameters of the same name are commented out in the generated part.

## Broken shaders

vkBasalt does not support every ReShade shader. Every run therefore checks all shaders with `vkbasalt-shader-check`, which compiles them and renders with them on your GPU. The ones that fail are blacklisted: they get no entry in the config and are not offered in the overlay. The end of the output tells you about it:

```
checked 82 shaders: 81 work, 1 blacklisted
  Flair: crashed while being rendered (signal 11)
newly blacklisted: Flair
blacklist: /path/to/build/blacklist.txt
```

The blacklist is made anew on every run, so a shader comes back as soon as it works. The result depends on your GPU and driver; run `run.sh` again after changing them.

`vkbasalt-shader-check` is installed with the [fork of vkBasalt](https://github.com/martin-kuenzel/vkBasalt#building-from-source). It is searched in `PATH` and in `~/.local/bin`; set `VKBASALT_SHADER_CHECK=/path/to/vkbasalt-shader-check` if it is somewhere else. If it is missing or fails, you get a warning and all shaders are used unchecked. `./run.sh --no-check` skips the check.

To decide yourself, add lines to `shaders_blacklist.conf`:

```
# never use this shader, the reason is optional
Flair  # too slow
# always use this shader, even if the check fails
!Vibrance
```

These entries also apply with `--no-check`.

If a shader includes the `.fx` file of a blacklisted one, it cannot work either. The shaders are then checked a second time and it is blacklisted, too. Keep the included one with `!Name` to avoid this.

## Configuring sources

Each line in `sources_reshade.conf` has the form `URL [REF]`; lines starting with `#` are comments.

```
# latest upstream version
https://github.com/CeeJayDK/SweetFX
# pinned to a branch, tag or full commit SHA
https://github.com/example/shaders <REF>
```

Only `https` URLs are accepted. Without a `REF` you get the latest upstream version. Pin a full commit SHA for reproducible, reviewed builds.

If several sources contain a file with the same name, the source listed first wins and a warning is printed.

## Shader parameters

vkBasalt has a single global namespace for config keys ([background](https://github.com/DadSchoorse/vkBasalt/pull/46#issuecomment-570783537)). This has two consequences for the generated config:

- Parameters whose name collides with an effect, that have different defaults in several shaders, or that are a vector or computed in another shader, are written commented out. Uncommenting one sets it for every shader that has a parameter with that name.
- Vector parameters (`float2`, `float3`, `float4`) are left out, because vkBasalt would set all components to the same value. The shaders use their built-in defaults instead.

The config parsing in `run.sh` follows vkBasalt's [`src/config.cpp`](https://github.com/DadSchoorse/vkBasalt/blob/master/src/config.cpp) (checked against the `master` branch in December 2026).

## Security

Shader repositories are third-party code that gets downloaded to your machine and compiled by vkBasalt, and `run.sh` already compiles and runs them on your GPU for the check. Only add sources you trust, and pin the commit you have reviewed.

## Development

| Path | Purpose |
| --- | --- |
| `run.sh` | downloads, merges and checks the shaders, generates the config |
| `lib/parse_uniforms.awk` | extracts parameters from shader files |
| `sources_reshade.conf` | list of shader repositories |
| `shaders_blacklist.conf` | shaders to always leave out or to always keep |
| `vkBasalt.conf.default.head` | head of the generated config |
| `tests/` | offline tests, with a fake `vkbasalt-shader-check` |

```sh
shellcheck run.sh
bats tests
```

CI runs both on pull requests and on pushes to `develop` and `main`.

## Decisions

Deliberately left as they are for now:

- **Shader sources are not pinned.** `sources_reshade.conf` follows the latest upstream versions, so updates arrive without maintenance. The price is that builds are not reproducible and new upstream code is used unreviewed. `build/sources.log` records the commits of each build, so you can return to one that worked (see [Usage](#usage)). To change this, add a commit SHA to each source (see [Configuring sources](#configuring-sources)).
- **CI does not block merges into `main`.** A ruleset requires pull requests and forbids deletion and force pushes, but no status check is required. To change this, require the `test` check in the ruleset.

## License

GNU General Public License, version 3 or (at your option) any later version (SPDX: `GPL-3.0-or-later`), see [LICENSE](LICENSE). The downloaded shaders are not part of this repository and have their own licenses.
