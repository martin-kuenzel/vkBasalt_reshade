# vkBasalt_reshade

`run.sh` downloads the ReShade shader repositories listed in `sources_reshade.conf`, merges them into one directory and generates a matching `vkBasalt.conf` for [vkBasalt](https://github.com/martin-kuenzel/vkBasalt).

The config starts with the contents of `vkBasalt.conf.default.head`, followed by an entry for every shader found and its parameters with their default values.

## Requirements

- bash, git, awk, GNU coreutils and findutils
- [martin-kuenzel/vkBasalt](https://github.com/martin-kuenzel/vkBasalt), a fork of [DadSchoorse/vkBasalt](https://github.com/DadSchoorse/vkBasalt), to use the result. Build it from source as described in its [README](https://github.com/martin-kuenzel/vkBasalt#building-from-source).

## Usage

```sh
./run.sh
```

The result is written to `build/`:

- `build/vkBasalt.conf`: the generated config
- `build/shaders/Merged/`: symlinks to all shaders and textures

The build is staged and only replaces the previous one when it is complete.

| Exit code | Meaning |
| --- | --- |
| 0 | success |
| 1 | error, the previous build is untouched |
| 2 | wrong usage |
| 3 | built, but one or more sources failed |

### Using the result

No ReShade shader is active by default. List the ones you want in `effects` in `build/vkBasalt.conf`, separated by colons; built-in effects such as `cas` can be mixed in:

```ini
effects = "cas:Vibrance"
```

Then point vkBasalt to the config:

```sh
ENABLE_VKBASALT=1 VKBASALT_CONFIG_FILE=/path/to/build/vkBasalt.conf yourgame
```

Alternatively, copy it to `~/.config/vkBasalt/vkBasalt.conf`; then `ENABLE_VKBASALT=1` is enough.

- The config contains absolute paths into `build/`, so keep that directory even if you copy the config. Run `run.sh` again after moving it.
- Every run regenerates `build/vkBasalt.conf`. Put personal defaults such as `effects` into `vkBasalt.conf.default.head`, or work on a copy.
- A key set in `vkBasalt.conf.default.head` takes precedence: shader parameters of the same name are commented out in the generated part.
- vkBasalt does not support every ReShade shader, see its [FAQ](https://github.com/martin-kuenzel/vkBasalt#does-every-reshade-shader-work).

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

## Security

Shader repositories are third-party code that gets downloaded to your machine and compiled by vkBasalt. Only add sources you trust, and pin the commit you have reviewed.

## Development

| Path | Purpose |
| --- | --- |
| `run.sh` | downloads, merges and generates the config |
| `lib/parse_uniforms.awk` | extracts parameters from shader files |
| `sources_reshade.conf` | list of shader repositories |
| `vkBasalt.conf.default.head` | head of the generated config |
| `tests/` | offline tests |

```sh
shellcheck run.sh
bats tests
```

CI runs both on pull requests and on pushes to `develop` and `main`.

## Decisions

Deliberately left as they are for now:

- **Shader sources are not pinned.** `sources_reshade.conf` follows the latest upstream versions, so updates arrive without maintenance. The price is that builds are not reproducible and new upstream code is used unreviewed. To change this, add a commit SHA to each source (see [Configuring sources](#configuring-sources)).
- **`main` has no branch protection.** CI reports failures but does not block merges. To change this, require the `test` status check for `main` in the GitHub repository settings.

## License

GNU General Public License, version 3 or (at your option) any later version (SPDX: `GPL-3.0-or-later`), see [LICENSE](LICENSE). The downloaded shaders are not part of this repository and have their own licenses.
