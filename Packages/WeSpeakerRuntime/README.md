# WeSpeaker Core ML runtime subset

Adapted from [speech-swift](https://github.com/soniqo/speech-swift) commit `a57702e6f523fa36ac5532d2bdc5f35f701a052c`, Apache 2.0. The subset keeps its Core ML log-mel feature extraction and model execution, removes MLX and downloader dependencies, bounds inputs to 2–10 seconds of mono 16 kHz audio, and fixes the lifetime of the in-place mel buffer pointer. Model files are separate and their conversion and upstream license notices both apply. Output parity against the evaluated upstream implementation must be checked before use.
