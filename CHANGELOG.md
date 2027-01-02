# Changelog

## [0.2.8](https://github.com/us/kagu/compare/v0.2.7...v0.2.8) (2027-01-02)


### Bug Fixes

* **build:** ship the notices of SpeexDSP, Sparkle and Silero VAD ([6a6f040](https://github.com/us/kagu/commit/6a6f040dc445bcc09ab10e510f24be95b33b2efb))
* **calls:** offer to record the rest of a call after sleep ([76188d3](https://github.com/us/kagu/commit/76188d35e167fe5bf9c8d50131ea97957a002579))
* **calls:** record through a short headset gap and offer the rest ([7cd898d](https://github.com/us/kagu/commit/7cd898d9ef5393a9da2955630e27a9af5019a04b))
* **calls:** save first, then read the audio processes for the log ([c35f5da](https://github.com/us/kagu/commit/c35f5da8839e4b32aa4c2d5d9397a81873367ae9))
* **capture:** try a failed start again ([27bf0c2](https://github.com/us/kagu/commit/27bf0c285f9d62ff62e58158ff270af4997951ba))
* import stray files, dismiss failed rows, show the right download ([7de6bb4](https://github.com/us/kagu/commit/7de6bb4f3fccc7ceac6f6bbb8a9b99cc64ae34ec))
* keep downloads, imports and call questions from being lost ([b7c79ad](https://github.com/us/kagu/commit/b7c79ad4d6980710a572f5fd8e9da78b1909b7f1))
* keep real words in other languages and follow folder renames ([beeef95](https://github.com/us/kagu/commit/beeef9595a7fd7fd4d1590c58a45a36dcaa1f85e))
* keep recording a room when a later call ends ([106924e](https://github.com/us/kagu/commit/106924e3181894321f2de5c00c41ef196129fe14))
* **save:** clear the error of an earlier try once its file is saved ([8328cd9](https://github.com/us/kagu/commit/8328cd962734684331f02237799bd625eab907d6))
* **save:** keep the raw file when the two sides cannot be kept apart ([3235b9d](https://github.com/us/kagu/commit/3235b9d131efee29e4492310e5b04e56a4ccd24b))
* **save:** try again only with room, and keep what was not read ([44be2f8](https://github.com/us/kagu/commit/44be2f8e82f09e9de88ff864db541b5d383c8df8))
* say in Settings which recording goes on after a call ([62cdf8a](https://github.com/us/kagu/commit/62cdf8aca4784eff8acc295d28a955a77529d50a))


### Performance Improvements

* read transcripts without a regex on every line ([298bc10](https://github.com/us/kagu/commit/298bc10ff70abd1c458c88c9292544133da12a84))

## [0.2.7](https://github.com/us/kagu/compare/v0.2.6...v0.2.7) (2026-11-06)


### Bug Fixes

* **calls:** ask only for browsers and call apps unless turned on ([f390072](https://github.com/us/kagu/commit/f390072f070d1bd9b9f4023a74eb91d1d9b0bcf7))

## [0.2.6](https://github.com/us/kagu/compare/v0.2.5...v0.2.6) (2026-11-05)


### Features

* give a default-named recording a title from its summary ([e3d8ba0](https://github.com/us/kagu/commit/e3d8ba0a029b0aac64f69862892bbb49025a15e3))
* name the other speaker in a transcript ([0cd3fff](https://github.com/us/kagu/commit/0cd3fff9dbd4a5b4e49bd8eddabce1f310d411e5))
* replace a misheard word everywhere in a transcript ([84f1374](https://github.com/us/kagu/commit/84f1374320cfd1fdfb048e5044acf638865bb1be))
* summary, decisions and action items made on this Mac ([2045de6](https://github.com/us/kagu/commit/2045de6a742c39571291d1346ec23ca71c8a6986))


### Bug Fixes

* build the summary with the macOS 26 SDK too ([729dc3f](https://github.com/us/kagu/commit/729dc3f0cbe4770885195a1dad12717bfbf2c575))
* **calls:** ask to record when any app holds the mic ([d7f9329](https://github.com/us/kagu/commit/d7f93294dafbfefac37bdb41b3746199b0001851))
* split a time stamp sum that timed out the type checker on CI ([291fb7a](https://github.com/us/kagu/commit/291fb7a26d08131eca2e920e3f7e4fe63e002c2b))

## [0.2.5](https://github.com/us/kagu/compare/v0.2.4...v0.2.5) (2026-10-28)


### Features

* watch for calls with a small helper so Kagu can stay closed ([6b6501a](https://github.com/us/kagu/commit/6b6501a60f15a19075e85b4f41d31895ae7000f1))

## [0.2.4](https://github.com/us/kagu/compare/v0.2.3...v0.2.4) (2026-10-28)


### Features

* open at login so calls are noticed without opening Kagu ([64c5571](https://github.com/us/kagu/commit/64c55711febda7789ce9cb0ae34a71eb1d263926))

## [0.2.3](https://github.com/us/kagu/compare/v0.2.2...v0.2.3) (2026-10-28)


### Features

* playback speed, follow along, undo trash and a menu bar timer ([bc18e7b](https://github.com/us/kagu/commit/bc18e7b41071ea0ab045e7b42ce0dc1b6b82bd3a))

## [0.2.2](https://github.com/us/kagu/compare/v0.2.1...v0.2.2) (2026-10-28)


### Features

* import audio files (from the phone) into the library ([d641f5d](https://github.com/us/kagu/commit/d641f5d54998a56b016b63481af5bc6bc6bf8fb2))
* record raw audio at 16 kHz and set disk space aside while recording ([bf18b96](https://github.com/us/kagu/commit/bf18b96e908efa62af10cdf0b2f83192785675e9))
* save recordings as mono 16 kHz audio, about half the size ([b485c96](https://github.com/us/kagu/commit/b485c9687a5e20ee3575fd499e5f250dbafaee6c))


### Bug Fixes

* keep recording when the disk fills, in the space set aside ([9e2c063](https://github.com/us/kagu/commit/9e2c0633baf18b8398ac89d2f948e4f9c19dc312))
* save before the disk fills and notify when a recording stops ([8445a8f](https://github.com/us/kagu/commit/8445a8fb062d187e45fa2bfb334434f646b0bf66))

## [0.2.1](https://github.com/us/kagu/compare/v0.2.0...v0.2.1) (2026-10-27)


### Features

* notice calls, offer to record them and to stop when they end ([c40d9cf](https://github.com/us/kagu/commit/c40d9cf52046ff2b477f7a2505780737c948552e))
* row menu with rename and Finder tags, rename while transcribing ([e5852c2](https://github.com/us/kagu/commit/e5852c22b29be57340ce996aaef1e4054868f7a3))
* update itself with Sparkle, never during a recording ([e2feb61](https://github.com/us/kagu/commit/e2feb6147f00f11d845b0704e21d504727d5b154))


### Bug Fixes

* show the recording title as text, edit it in place ([b5291c2](https://github.com/us/kagu/commit/b5291c29e8facdf8798d64c319c339ba1ae5ab1e))
* take speakers and order from the two tracks ([82195a4](https://github.com/us/kagu/commit/82195a49719def9227c31d99234bca91d7c5333c))
