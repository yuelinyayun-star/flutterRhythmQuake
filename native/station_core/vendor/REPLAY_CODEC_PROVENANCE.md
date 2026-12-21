# Native replay legacy ZIP source provenance

These two path dependencies are copied from the exact crates.io distributions;
their crate checksums were verified before unpacking.
The upstream license files remain next to the sources. The project-level
THIRD_PARTY_NOTICES file includes applicable binary notices.

| crate | exact distribution SHA-256 | algorithm delta |
|---|---|---|
| liblzma-sys 0.4.11, bundling XZ Utils 5.8.5 | EA5E526ACEDFC1EC9B7172B6705BC9D6434E1F1B51E9708E6CD6F3370F344342 | [Private XZ replay block-policy hook](patches/liblzma-sys-0.4.11-rq-xz95-hook.patch) (SHA 27EDCA8FFFA5FDB90902B0A65FED595E855671643CB09BA2D0C26E026397D189) |
| lzma-rust2 0.26.1 | 77B1EF24C57B441D91C7F70C72848BA55B1CF17838843D0A4EA75A9115284221 | [LZMA14 exact-distance opt-in](patches/lzma-rust2-0.26.1-rq-lzma14-exact-distance.patch) (SHA 23925B9B7A984B61F7454FAF260249EF5280AC31FCD85946A775464CDACFD45D) |

XZ's patched stream_decoder.c is byte-exact LF SHA
0753BD095FAB7627E5BAFAF78F89E632D9A9B6C22D3901D46D90D39DD69B7369.
The same liblzma-sys build.rs has one separate build-only change (SHA
397F49EA2F5DC300534B853D519F36C71D9D5F910F1713A17D2AE636A5885A1E →
6481E8101CE9DD90D0494596D83AB756FFCC0BBE1EB999C9D516D53E7631224C):
declare config.h and xz/src as Cargo rebuild inputs. This does not alter
the C compile list, link mode, filters or checksum behavior.

This code is compiled by the Windows and Android native targets, never by
the Web target. No Android raw-prepared op52 writer is included in this set.

Production source is a subset of the exact crate distributions: native selected compiler inputs and headers, Rust source/manifests, README and licenses. Unused XZ scripts, CLI, CI, tests, build systems and manual pages and the unused Rust example/test source trees are not redistributed in this subset. See the integration manifest for the precise file list.
