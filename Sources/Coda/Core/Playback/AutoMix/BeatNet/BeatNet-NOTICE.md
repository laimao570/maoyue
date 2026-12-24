# BeatNet model notice

MeloX includes a Core ML conversion of the generic BeatNet model by Mojtaba
Heydari.

- Source: https://github.com/mjhydri/BeatNet
- Paper: “BeatNet: CRNN and Particle Filtering for Online Joint Beat,
  Downbeat, Tempo and Meter Tracking”
- Original model license: Creative Commons Attribution 4.0 International
  (CC BY 4.0)
- Changes: the PyTorch network was exported as a fixed 32-second Core ML
  ML Program with FP16 compute precision. The model returns beat and downbeat
  activation probabilities; feature extraction and temporal decoding run in
  MeloX.

The full license text is available at:
https://creativecommons.org/licenses/by/4.0/legalcode

Attribution (CC BY 4.0): BeatNet model by Mojtaba Heydari, via the
MeloX Core ML conversion; changes as described above. This notice
must ship with the model.

## Known risks (prototype status)

- Weight provenance: the bundled `BeatNetBDA.mlpackage` weights come
  from the MeloX conversion, not from a conversion performed or
  verified in this repository. If the weights are missing or the
  model output is unusable, analysis falls back to the energy
  envelope tier and no beat grid is fabricated.
- Feature alignment: the extractor must match the model's training
  preprocessing exactly (22,050 Hz, 32 s window, 1,600 frames x 272
  features, Hann window, 2,048-point FFT, 136 triangular filters).
  Any drift silently degrades beat confidence; the planner's 0.35
  confidence floor downgrades to the envelope tier in that case.
- On-device accuracy has not been measured against a labelled
  corpus in this project; treat smart transitions as a prototype.
