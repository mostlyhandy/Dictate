# Third-party software and models

The [MIT license](LICENSE) applies to Dictate’s own code. This source tree contains no speech model weights. Swift Package Manager resolves FluidAudio at the revision in [Package.swift](Package.swift). The app downloads model assets separately. Their licenses remain in effect.

| Component | Use | Source and terms |
| --- | --- | --- |
| Sparkle 2.11.1 | Signed updates in official downloads | [Source and license](https://github.com/sparkle-project/Sparkle/tree/2.11.1) · MIT and bundled third-party notices |
| FluidAudio by FluidInference | Audio processing, speech recognition and synthesis | [Pinned source](https://github.com/FluidInference/FluidAudio/tree/0c0f113e8db4b862b19a99ce9fd7c9da73324f5f) · [Apache 2.0](https://github.com/FluidInference/FluidAudio/blob/0c0f113e8db4b862b19a99ce9fd7c9da73324f5f/LICENSE) |
| NVIDIA Parakeet TDT 0.6B v3, Core ML conversion by FluidInference | Transcription | [Original](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) · [Core ML model](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) |
| FluidInference speaker diarization models | Optional local speaker labels | [Core ML models and terms](https://huggingface.co/FluidInference/speaker-diarization-coreml) · [pyannote community-1](https://huggingface.co/pyannote/speaker-diarization-community-1) · [VBx notice](https://github.com/FluidInference/FluidAudio/blob/0c0f113e8db4b862b19a99ce9fd7c9da73324f5f/ThirdPartyLicenses/vbx-LICENSE.md) |
| Kokoro-82M by hexgrad, Core ML conversion by FluidInference | English reading voices | [Original](https://huggingface.co/hexgrad/Kokoro-82M) · [Core ML model](https://huggingface.co/FluidInference/kokoro-82m-coreml) · [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0) |

Dictate uses the converted models without modifying their weights. FluidAudio includes work from other projects. See its [third-party licenses](https://github.com/FluidInference/FluidAudio/tree/0c0f113e8db4b862b19a99ce9fd7c9da73324f5f/ThirdPartyLicenses), including fastcluster and the Kokoro conversion notices. Before distributing binaries or model files, review the exact artifacts and include the applicable licenses, notices and attributions.

Tailscale is an optional, separately installed application. ChatGPT is an optional service. Neither is bundled. Bun and FFmpeg are optional development tools.
