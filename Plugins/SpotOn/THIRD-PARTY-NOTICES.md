# Third-party notices

SpotOn is licensed under the MIT licence, see the LICENSE file of the source repository
https://github.com/stiefenm/spoton. The bundled helper binaries in `Bin/` contain the third-party
components listed below. The components under MPL-2.0 are compiled into the librespot-based helper
`Bin/<platform>/spoton`. The same binaries are also published as separate downloads on the releases
page of the source repository; this notice applies to them as well.

## Symphonia (MPL-2.0)

| Crate | Version | Licence | Source |
|-------|---------|---------|--------|
| `symphonia` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia/0.5.5 |
| `symphonia-bundle-flac` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-bundle-flac/0.5.5 |
| `symphonia-bundle-mp3` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-bundle-mp3/0.5.5 |
| `symphonia-codec-vorbis` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-codec-vorbis/0.5.5 |
| `symphonia-core` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-core/0.5.5 |
| `symphonia-format-ogg` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-format-ogg/0.5.5 |
| `symphonia-metadata` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-metadata/0.5.5 |
| `symphonia-utils-xiph` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-utils-xiph/0.5.5 |

The Symphonia files are used unmodified. The source code of exactly these versions is available at
https://github.com/pdeljanov/Symphonia (tag v0.5.5) and at the crates.io pages in the table.

The text of the Mozilla Public License 2.0 is at https://www.mozilla.org/MPL/2.0/.

## priority-queue (used under MPL-2.0)

priority-queue is offered under "LGPL-3.0-or-later OR MPL-2.0". SpotOn uses it under MPL-2.0.

| Crate | Version | Licence | Source |
|-------|---------|---------|--------|
| `priority-queue` | 2.7.0 | MPL-2.0 | https://crates.io/crates/priority-queue/2.7.0 |

The priority-queue files are used unmodified. The source code of this version is available at the
crates.io page in the table; the project repository is https://github.com/garro95/priority-queue.
The licence text is the same as above.

## Other components

The helper binaries also link further Rust crates, mostly under MIT or Apache-2.0 licences and some
under other permissive licences (for example Unicode-3.0, ISC, BSD, Zlib and CDLA-Permissive-2.0).
Their notices are not yet listed here.
