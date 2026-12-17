# Milestone 4 plan: optional AI (draft)

Status: draft, 2026-12-16. The tiers and models below come from published, user-reported
results (one or two people per machine, few on Debian) and must be confirmed by our own
tests (below) before they ship. Models change every few months: pick again when M4 starts.

## Decided

- **AI is in v1, and the user chooses.** At first login after install (not in the live
  session) Vesper checks the machine and shows the tiers that fit, with what each does,
  its download and its disk space, plus **Off**. Nothing is preselected: the user picks.
  Nothing downloads or runs before that. The choice can be changed later in Settings.
- **Everything works with AI off.** Every AI feature sits on a fast non-AI version (name
  search, then meaning; typed launcher search, then plain language; manual tags, then
  suggested ones). With AI off there is no AI process at all.
- **Licenses:** Apache 2.0 or MIT models only, so Vesper can offer the downloads with no
  extra terms.
- **Cloud mode** (opt-in, off by default): one setting, a server address and an optional
  key (kept in KWallet), which covers (a) the user's own account with any provider that
  speaks the OpenAI-compatible API and (b) the user's own machine on their network (for
  example Ollama on a desktop). No Vesper-run service. A visible indicator shows whenever
  a request leaves the device; Vesper shows what will be sent, and never attaches files
  without asking.

## Tiers (to be confirmed)

| Tier | Machine | Models (4-bit) | Download | Free disk |
|---|---|---|---|---|
| **Off** | Vesper's minimum: 64-bit, 4 GB RAM, 2 cores | none | 0 | 0 |
| **Basic** | 8 GB RAM, 4 cores, AVX2 | Qwen3-Embedding-0.6B + Qwen3.5-2B, loaded on demand; Qwen3.5-0.8B on machines the speed check finds slow | about 2 GB | 8 GB |
| **Standard** | 16 GB RAM + an AMD Radeon 680M/780M or newer integrated GPU (Vulkan); Intel Iris Xe and other iGPUs run on the CPU | Embedding + Qwen3.5-4B | about 4.3 GB | 12 GB |
| **Performance** | A discrete GPU with 8-16 GB + 16-32 GB RAM | Embedding + Qwen3.5-9B. Option with 32 GB RAM: the Plus model with its experts in system RAM | about 7 GB | 18 GB |
| **Plus** | A 24 GB GPU + 32 GB RAM, AMD Strix Halo with 64 GB or more, or 48 GB+ of fast DDR5 without a GPU (slow to read long documents) | Embedding + Qwen3.6-35B-A3B, or Qwen4-35B-A3B if our tests show it is worth its size | 24 GB (3.6) / 33 GB (4) | 35 / 50 GB |

- Free disk is about twice the download: room for updates, the runtime and the index.
- Reading images (photo tags, "what's in this picture") needs each Qwen3.5 model's separate
  vision file (about 0.7-0.9 GB), downloaded only when that feature is turned on. Tagging a
  whole photo library uses a small image model (CLIP or SigLIP class); the language model
  reads a single photo when asked.
- Qwen4-35B-A3B keeps an 11.5 GB lookup table outside the GPU, read from the SSD while it
  runs (about 2.4x slower from a hard disk): Plus and the Performance option need an SSD.
- The specs only narrow the choice. A short speed check at first login (a tiny model, about
  10 s) decides, and the recommended tier never leaves the desktop under 4 GB of free RAM.
- `vesper-ai-tier` (today low/mid/high, and it rates any 16 GB machine "high") is rewritten
  for these tiers. The model list lives in a data file, not in code.

Published results behind the tiers (generation speed, 4-bit, one user each unless noted):
Qwen3.5-2B about 9 tok/s on a 4-core i3 with 7.4 GB (CPU); Qwen3.5-4B about 25 tok/s on a
Radeon 780M (18 on its CPU); Qwen4-35B-A3B about 125 tok/s on an RTX 3090, 25-35 on an
RTX 3060 12 GB with 32 GB RAM, 45-73 on Strix Halo (several users), 12-14 on a 64 GB CPU
at 2-bit (no 4-bit CPU-only result published). Nobody has published memory use with a
desktop and browser open, desktop smoothness during inference, or embedding speed.

## Runtime and rules

- **Bundle a pinned llama.cpp** (`llama-server`), Vulkan by default, CUDA optional on
  NVIDIA. Not Ollama: its stable release couldn't turn off Qwen3.5's thinking mode (short
  answers took minutes) and couldn't load Qwen4 when it came out.
- **Thinking off** for system tasks (tags, rewrites, launcher); on only for an explicit
  "think harder" request.
- **On demand:** models load when needed and unload after about a minute idle; on 8-16 GB
  machines the embedding model and the language model are not kept loaded together.
- **Background AI** (indexing, tagging) runs only on AC power while the user is away, at
  low priority.
- The content index (embeddings, extracted text) lives in the encrypted home folder,
  follows the search exclusions, and is deleted when AI is turned off. AI output is
  labelled and can be undone; no AI action happens without the user confirming it.

## Our own tests (before the tiers ship)

| Machine | Tier | Measures |
|---|---|---|
| Lenovo laptop, Ryzen 6000, Radeon 680M, 16 GB | Standard (and Basic, with RAM capped to 8 GB) | `llama-bench` prompt and generation speed, Vulkan vs CPU; memory with Plasma and Brave open; compositor frame times during inference; battery vs AC; heat over 10 minutes; embedding speed |
| Desktop, RTX 3060 Ti (8 GB), 32 GB RAM | Performance | The same, plus Qwen3.5-9B fully on the GPU, and the Plus models (Qwen3.6 and Qwen4) with their experts in system RAM, which also measures the cheaper way into Plus; CUDA vs Vulkan |
| A rented 24 GB GPU, for an hour | Plus | Qwen3.6 vs Qwen4: speed, memory, and answer quality on Vesper's own tasks |

Pass marks to start from: generation at least 10 tok/s for short tasks, prompt reading
fast enough that a one-page summary starts within 5 s, no dropped frames in normal desktop
use while a model runs, and at least 4 GB of RAM left free.
