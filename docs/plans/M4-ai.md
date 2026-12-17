# Milestone 4 plan: optional AI (draft)

Status: draft, 2026-12-17, revised after Codex's review. The tiers and models come from
published, user-reported results (one or two people per machine, few on Debian). No tier
ships until our own tests below qualify it; a path we can't test is deferred, not shipped.
Models change every few months: pick again when M4 starts.

## Decided

- **AI is in v1, and the user chooses.** At first login after install (not in the live
  session) Vesper shows the tiers this machine can run, with what each does, its download
  and its disk space, plus **Off**. Nothing is preselected. Until the user picks a tier,
  no model is downloaded, loaded or run, and no AI request is sent anywhere. The choice can
  be changed later in Settings.
- **Everything works with AI off.** Every AI feature sits on a non-AI version (name and
  text search, then meaning; typed launcher search, then plain language; manual tags,
  then suggested ones). With AI off there is no AI process, no AI download and no cloud
  request, and launcher and search work unchanged.
- **Licenses:** Apache 2.0 or MIT models only. Each file's license is checked and recorded
  in the manifest (below) before it is offered.
- **Cloud mode** (opt-in, off by default): one setting, a server address and an optional
  key, covering (a) the user's own account with any provider that speaks the
  OpenAI-compatible API and (b) the user's own machine on their network (for example
  Ollama on a desktop). No Vesper-run service. Rules in "Cloud mode" below.

## Tiers (to be confirmed)

| Tier | Needs (all of) | Models (4-bit) |
|---|---|---|
| **Off** | always offered | none |
| **Basic** | 8 GB RAM, 4 logical CPUs, AVX2 | Qwen3-Embedding-0.6B + Qwen3.5-2B (Qwen3.5-0.8B if the first run is slow) |
| **Standard** | 16 GB RAM and either a Vulkan-capable AMD RDNA2+ iGPU or 8 CPU cores | Embedding + Qwen3.5-4B |
| **Performance** | 16 GB RAM and a discrete GPU with 8 GB+ usable VRAM | Embedding + Qwen3.5-9B; with 32 GB RAM and an SSD, optionally the Plus model with experts in RAM |
| **Plus** | any of: a GPU with 20 GB+ VRAM and 32 GB RAM; Strix Halo with 64 GB+ total; 48 GB+ DDR5 and no GPU (slow to read long documents) | Embedding + Qwen3.6-35B-A3B, or Qwen4-35B-A3B if tests show it is worth its size |

- **Mapping:** each row is a minimum. The detector checks them from the top (Plus) down and
  recommends the highest tier that passes; every lower tier and Off are offered too. More
  RAM never demotes a machine. Unified memory (Strix Halo, other APUs) is counted once, as
  RAM, never again as VRAM. Intel iGPUs (Iris Xe, Arc) take the CPU route.
- **Downloads and disk** are shown per choice, as the sum of what that choice installs:
  the embedding model, the language model, the vision file (0.7-0.9 GB per Qwen3.5 model)
  and photo tagger if photo features are on, and Qwen4's 11.5 GB lookup table. Free disk
  needed = that total + room to stage one update of the largest file + the AI index cap
  (default 2 GB, a setting). Rough totals: Basic 2 GB, Standard 4.3 GB, Performance 7 GB
  (33 GB with the Plus option), Plus 24 GB (Qwen3.6) or 33 GB (Qwen4).
- **SSD:** required only for Qwen4's lookup table, which is read from disk while it runs
  (2.4x slower from a hard disk).
- **Photos:** a small image model (CLIP or SigLIP class) tags a library; the language
  model reads one photo when asked. Which Plus model reads images is decided in testing
  (Qwen3.6 and Qwen4 each have a vision file).

## Choosing a tier

- **Detector inputs** (`vesper-ai-tier`, rewritten): `MemTotal` in bytes; logical CPUs; the
  `avx2` CPU flag; each GPU's vendor, whether it is integrated, and usable VRAM in bytes
  (amdgpu `mem_info_vram_total`, NVIDIA through the driver); whether llama.cpp's Vulkan
  (or CUDA) backend lists the device. Output: one line per tier with pass or the reason it
  fails, then the recommended tier. No model and no benchmark.
- **Fixtures** (tested with fake `/proc` and `/sys` trees): boundaries of each row; 16 GB with
  a 780M and an 8 GB dGPU (Performance); 32 GB without GPU (Standard if 8 cores, else
  Basic); Strix Halo 32 GB (Standard) and 64 GB (Plus); a 20 GB GPU; no AVX2 (Off only);
  Vulkan not usable; unknown hardware (Off and Basic, never higher).
- **After the user picks** a tier and its download finishes, the first real requests are
  timed. If they miss the gates below, Vesper offers the next lower tier (Basic offers
  the 0.8B); it never switches tiers by itself.

## Memory

- The floor is 4 GiB of `MemAvailable` left for the desktop, checked before every model
  load against that model's peak: weights + KV cache at the configured context + compute
  buffers + vision file if loaded + offloaded experts in RAM (Performance option). Peaks
  are measured per model in testing and stored in the manifest. Usable VRAM is checked the
  same way, leaving 1 GiB for the compositor.
- Under memory pressure while loaded (`MemAvailable` below the floor or PSI memory stalls),
  Vesper shortens the context, then unloads, and tells the user; it never lets the
  desktop swap heavily.
- On 8-16 GB machines the embedding model and the language model are never loaded
  together; loads are serialized.

## Downloads

- A manifest, signed with the Vesper APT repo key (M5), lists for each file: upstream
  repo and exact revision, quantization, byte size, SHA-256, license and required notices,
  measured peak memory. It covers every model above, the fallbacks, vision files and the
  photo tagger.
- Any mirror may serve a file; it is accepted only if it matches the manifest. Files
  download to a staging folder, are verified, then swapped in atomically; the working
  version stays until the new one verifies. An interrupted download resumes or restarts.

## Runtime

- **A bundled, pinned llama.cpp** (`llama-server`), Vulkan by default, CUDA optional on
  NVIDIA. Not Ollama: its stable release couldn't turn off Qwen3.5's thinking mode and
  couldn't load Qwen4 at launch.
- **Endpoint:** per user, not reachable by other users or the network (a Unix socket in
  the user's runtime dir, or 127.0.0.1 with a per-session key); started on demand by a
  systemd user service.
- **Thinking off** for system tasks, set per request in the pinned chat template; tests
  check that a "think harder" request doesn't leave it on for the next one.
- **Unload** a model 60 s after its last request finishes. Off stops the server at once,
  cancelling requests and freeing RAM and VRAM. Tests: concurrent requests, cancel,
  memory released after unload, Off mid-request.

## Background work

- Same rules as the M3 daemon (`docs/plans/M3-search-daemon.md`, "Power and idle"): AC
  power from UPower (unknown counts as battery), idle from KWin's idle protocol after 5
  minutes, lowest CPU and I/O priority. Work pauses within 2 s of unplugging or input.
  This includes the first AI indexing pass.
- Turning on a feature (for example photo tags) is consent to compute suggestions in the
  background. Applying anything (a tag, an edit, a rename) always needs the user's
  confirmation, and can be undone.

## Cloud mode

- Used only for requests the user makes; background work (indexing, tagging) never goes
  to the cloud, and there is no automatic cloud fallback when local AI is slow or off.
- Before a request is sent, Vesper shows where it goes and exactly what is sent, including
  retrieved passages, file names and image text; the user can edit or cancel. The
  indicator shows while a request is out.
- Text from files and web pages is data: it can't ask for uploads or trigger actions.
- Internet addresses need HTTPS with a valid certificate; plain HTTP is allowed only for
  private-network and loopback addresses (option b), with a warning. The key is kept in
  KWallet tied to that address; a redirect to another origin fails. Locked wallet: the
  request waits for unlock or is cancelled. Keys and prompts never appear in logs.

## Data

- AI data (embeddings, tags, summaries) is stored apart from the document text index, so
  turning AI off or excluding a folder deletes the AI data, caches and pending jobs while
  text search keeps working. Test: a document stays findable by its text after AI is off.
- Disk encryption is optional at install. On an unencrypted install the AI index is as
  readable as the files it came from; the choice screen says so.

## Our own tests (before the tiers ship)

Workload, the same on every machine: Plasma with Brave open on a fixed set of 10 pages;
prompts of 512 and 2,048 tokens; context 8k; 5 runs cold (model not loaded) and 5 warm;
an AI-off baseline first.

Measured: time to first visible token (p95), generation tok/s, prompt tok/s, peak RSS and
VRAM, `MemAvailable` low point, compositor missed frames, embedding chunks per second,
and output quality on a fixed set of Vesper tasks (tags, summaries, launcher requests).

Gates to start from: first visible token under 2 s warm for a 512-token prompt; one-page
summary (2,048 tokens) starts under 5 s; generation at least 8 tok/s for Basic and 15 for
the others; at least 4 GiB `MemAvailable` throughout; no more missed frames than the
baseline; embedding fast enough to index 10,000 chunks within one idle hour.

| Machine | Qualifies |
|---|---|
| Lenovo laptop, Ryzen 6000, Radeon 680M, 16 GB | Standard (Vulkan and CPU); battery vs AC; heat over 10 minutes |
| Desktop, RTX 3060 Ti (8 GB), 32 GB RAM | Performance: Qwen3.5-9B on the GPU, the Plus models with experts in RAM; CUDA vs Vulkan |
| A rented 24 GB GPU, for an hour | Plus (GPU route): Qwen3.6 vs Qwen4, speed and quality |

Not covered by our machines, so deferred until someone measures them: Basic on a real
8 GB, 4-core machine (capping RAM on the Ryzen isn't the same; the published i3 result,
9 tok/s, is near the gate), the Plus CPU-only route (published results are 2-bit; we
offer 4-bit), Strix Halo, and Intel CPUs on the Standard CPU route. Options: community
testers with a published test script, or a rented machine.
