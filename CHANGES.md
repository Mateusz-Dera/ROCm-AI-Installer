Updated:
- ROCm to 10.1
- torch 2.13.0+rocm10.1.0, triton 3.8.0
- vLLM for Soprano to 0.29.1
- llama.cpp TurboQuant
- SillyTavern to 1.19.1
- Strata
- KoboldCPP
- ComfyUI
- ACE-Step-1.5
- Soprano
- OmniVoice
- Parakeet
- PartCrafter
- trellis.cpp
- TripoSplat
- AutoRemesher (with an automatic test)
- ARDY
- Krea 2 Turbo
- Automatic tests use amd-smi (rocm-smi is no longer shipped)
- Workaround for torch on ROCm 10.1 failing attention with heads wider than 256 (TripoSplat, Krea 2 Turbo)

Added:
- Idol (with an automatic test)
- JoVox (with an automatic test)
- Direct3D-S2 (with an automatic test)
- SkinTokens (with an automatic test)
- LATO.2 (with an automatic test)
- New SillyTavern backup: objects (characters, personas, groups, lorebooks, presets, extensions, settings) are backed up and restored together with their part of settings.json, with skip/merge/overwrite/copy on restore (with an automatic test). Backups made by the old system cannot be restored by it

Removed:
- vLLM Gemma 4
