# Community-1 runtime subset

This local package contains the Community-1 Core ML segmentation, embedding, PLDA/VBx clustering and reconstruction implementation from [soniqo/speech-swift](https://github.com/soniqo/speech-swift), commit `a57702e6f523fa36ac5532d2bdc5f35f701a052c`, under Apache 2.0; see `LICENSE`. It is not the upstream package.

Local changes remove the upstream downloader and broad AudioCommon/MLX dependency, require pre-resampled 16 kHz input, use the caller's Core ML compute-unit setting directly, and retain only the result types and speaker-ID compaction helper needed by Community-1. Model acquisition, integrity, lifecycle and audio conversion belong to the app's adapters. The algorithm and Core ML interfaces must be regression-tested against the evaluated upstream runtime when this subset changes. Model weights are not included in this package and carry their own CC BY 4.0 attribution requirements.
