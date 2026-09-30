# Media3 1.9.3 resource patch

Dependency: `androidx.media3:media3-extractor:1.9.3` (Apache-2.0).
The accompanying LICENSE is from the official 1.9.3 source tag.

Two source classes are copied under `src/main/java/androidx/media3/extractor`:

- `Mp3Extractor` → `BoundedMp3Extractor`, including references to its constructor
  and the renamed ID3 helper. No MP3 format rules are changed.
- `Id3Peeker` → `BoundedId3Peeker`, with a 256 KiB total ID3 budget checked before
  allocating the tag array. Exceeding it throws a dedicated IOException.

These names coexist with the upstream classes. All other parsing code comes from
the Maven artifact. The fixed version is strict because the MP3 class also uses
package-private upstream helpers. Applications using other Media3 versions must
align versions; upgrading requires reviewing/reproducing this patch and rerunning
the parser/playback checks, not just overriding Gradle resolution.

`tool/m7/vendor_media3.py <source-directory>` reproduces the copies from the
official sources JAR and LICENSE. Archive, upstream file, generated file and
license SHA-256 checksums are recorded in manifest.json. Never edit copies alone.

The cap is a resource policy, not a claim that larger ID3 tags are invalid MP3.
No data is downloaded at application runtime. Existing system MediaCodec still
decodes the extracted packets; Media3's player/output/network stack is not used.
