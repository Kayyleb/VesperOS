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
  needed = what is still to come + 2 GB, checked at each download, also of an update
  (which needs room for the old and the new file); then the AI index cap (default 2 GB, a setting). Rough totals: Basic 2 GB, Standard 4.3 GB, Performance 7 GB
  (33 GB with the Plus option), Plus 24 GB (Qwen3.6) or 33 GB (Qwen4).
- **SSD:** required only for Qwen4's lookup table, which is read from disk while it runs
  (2.4x slower from a hard disk).
- **Photos:** a small image model (CLIP or SigLIP class) tags a library; the language
  model reads one photo when asked. Which Plus model reads images is decided in testing
  (Qwen3.6 and Qwen4 each have a vision file).

## Choosing a tier

- **Detector inputs** (`vesper-ai-tier`): `MemTotal` in bytes; logical CPUs and cores; the
  processor's maker and its `avx2` flag; each GPU's vendor, whether it is integrated, and usable
  VRAM in bytes (amdgpu `mem_info_vram_total`, NVIDIA through the driver); whether llama.cpp's
  Vulkan (or CUDA) backend lists the device (comes with the runtime, #195). Output: one line per
  tier with pass or the reason it fails, then the recommended tier. No model and no benchmark.
- **How it reads them:**
  - Firmware, integrated graphics and the kernel keep part of the memory, so four fifths of a size count
    as that size; for a card's own memory it is 95 percent.
  - AMD graphics from RDNA1 on give their version in `ip_discovery`, and the kernel's list says
    which of them are part of the processor. Graphics the detector doesn't know count for nothing, and it
    says so; the processor still counts. That leaves out older AMD cards, such as an 8 GB RX 580,
    new ones until they are added, and Intel's cards, which don't say how much memory they have.
  - Basic on an 8 GB computer that keeps a whole GB for itself hasn't been measured. The check before
    every load (below, "Memory") decides there, and the 0.8B model is the way out.
  - Standard on the processor alone is only recommended for AMD's: Intel's isn't measured yet (below),
    and many of their cores are slow ones.
  - Vega in Ryzen laptops (9.3.0), the two compute units in desktop Ryzens (10.3.6) and the smallest laptop
    ones (10.3.7) don't count as graphics for Standard.
  - Memory set aside for integrated graphics counts as memory, but not where the processor does the
    work.
  - Whether memory is DDR5 can't be read without root, so Plus without a GPU isn't detected.
    That route is deferred anyway (below).
- **Before the choice, files only.** The first-login page (`docs/plans/welcome.md`) runs
  `vesper-ai-tier --files-only`: `/proc` and `/sys` alone (NVIDIA VRAM from sysfs where
  the driver exposes it; otherwise unknown, and a tier that needs it is never recommended,
  only offered as "checked after you choose"). It starts
  no llama.cpp, Vulkan or CUDA code and loads no GPU driver library. The backend check
  runs once the user has picked a tier, before the download; if the device isn't listed,
  Vesper offers the next lower tier and says why.
- **Fixtures** (tested with fake `/proc` and `/sys` trees): boundaries of each row; 16 GB with
  a 780M and an 8 GB dGPU (Performance); 32 GB without GPU (Standard if 8 AMD cores, else
  Basic); Strix Halo 32 GB (Standard) and 64 GB (Plus); a 20 GB GPU; no AVX2 (Off only);
  Vulkan not usable (with #195); unknown hardware (Off and Basic, never higher).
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

Built (#194): `vesper-ai-models`, in the package `vesper-ai`. `vesper-ai choose` runs it (below, "The choice").

- **The list** (`/usr/share/vesper/ai/models.list`) names for each model: Hugging Face repository and
  exact revision, file, byte size, SHA-256, license. It comes with the package, so APT's signature
  covers it (M5) and it needs no key of its own; a new model is an update of the package. Only Apache
  2.0 and MIT are accepted. The benchmark's list (`tools/bench/ai-bench.pins`) names the same files; a
  test compares them. Still to come in it: the measured peak memory (with #191's results), vision
  files, the photo tagger and the fallbacks.
- **Any server may send a file;** it is used only if size and SHA-256 match. HTTPS only, also after a
  redirect. Hugging Face and the network that sends its files (at the moment Amazon's) see the computer's
  address, which file it asks for, from which byte on, and that a Python program asks. The file tells the
  tier, and so roughly what computer it is. No name, no account, no word of Vesper. The choice screen has
  to say this in a sentence.
- **A tier changes as a whole.** New files lie beside the old ones until all are checked. Then
  `current.json`, which the runtime reads, is replaced in one step, and what isn't needed any more is
  deleted. A cut-off download goes on where it stopped; a damaged one starts again. `get` also reads what is
  here already, so it repairs a model that the disk has damaged.
- **For each person,** in `~/.local/share/vesper/ai-models`: no administrator password, and they go with the
  home folder. Two people with AI have the files twice; sharing them would need a service
  that runs as root and downloads.
- **2 GB of the disk stay free** at least, checked before the download.
- **For the runtime (#195):** a model can be replaced or removed while it is loaded, or just before. So it
  looks at `current.json` before each load and once a second, unloads what isn't in it any more, and treats
  a file that is gone as "no model". It doesn't check SHA-256; `check` and `get` do. After an update of the
  list the old model stays in use until somebody downloads the new one, so what the runtime has to know about
  a model (its peak memory) goes into `current.json` with it.
- **For the windows (first login, Settings):** `--progress` gives lines of JSON with a state, and the ending
  code tells no network (3), no room (4) and already running (5) apart. The download ends when its reader
  does. After about 30 seconds without a network it gives up.

## The choice

Built (#196): `vesper-ai`, the one command that the page at first login and the one in Settings use. They
only show what it says and pass on what somebody picks. Those pages come next.

- **`vesper-ai tiers`** says what there is to choose from: each tier with yes, no or unknown and why, its
  size, whether there is room for it, what is recommended, and whether the disk is encrypted (as in
  `docs/plans/welcome.md`, "Disk encryption"; swap counts, since it can hold what was in memory). A disk made
  of several is encrypted only if each of them is.
- **`vesper-ai choose TIER`** writes the choice down (`~/.config/vesper/ai.json`) and starts
  `vesper-ai-setup.service`, for that person. It looks once more, now with the graphics driver and
  llama.cpp's list of devices, downloads the models, and switches the sockets on. If the computer can't run
  the tier after all, nothing is downloaded and the earlier choice counts again.
- **It goes on by itself:** when the window is closed, after a restart, and every five minutes while there is
  no connection. A full disk or anything else waits for the person, or for the next login. The computer
  doesn't go to sleep by itself during the download; the lid and the menu still work. A connection that
  costs by the gigabyte isn't noticed yet.
- **`vesper-ai state`** says how far it is, and notices when the download has ended without a word. It is
  quick enough to be asked every second.
- **Two windows** can choose at the same time: one after the other gets its turn, and the last one counts.
- **`vesper-ai choose off`** ends a download and every answer at once and switches the sockets off. The models
  stay, for somebody who only wants to try without; `vesper-ai remove` deletes them. If Off didn't work,
  `state` says that too.
- **Offered only when something uses it:** each feature with AI leaves a file in `/usr/share/vesper/ai/uses` that
  says what it is good for. Without one, Welcome and Settings don't offer AI: nobody should download gigabytes
  for nothing. Settings has its page all the same once somebody has chosen, so there is always a way to Off.
- **Without a choice** there is no file, no service and no question to anybody. `tiers` and `state` only read,
  and `state` asks systemd about the download if there is one.

## Runtime

Built (#195): `vesper-ai-serve`, in the package `vesper-ai`, with a socket and a service for each person.
Switched off until somebody chooses AI; nothing asks it yet.

- **llama.cpp's server as a package of ours** (`vesper-llama`, #283): Debian's source, built for Debian 13
  with Debian's `ggml`, which brings a part for each kind of processor and one for Vulkan. So APT updates
  it and its source is published. CUDA isn't in it (Debian's is in contrib, for later, if NVIDIA cards need
  it). Not Ollama: its stable release couldn't turn off Qwen3.5's thinking mode and couldn't load Qwen4 at launch.
- **Two sockets in the person's runtime folder,** `vesper-ai/language.sock` and `vesper-ai/embedding.sock`,
  with the server's usual HTTP interface. Only that person can open them; nothing listens on a network
  address, so there is no key to keep.
- **On and off** (`vesper-ai choose`): `systemctl --user enable --now vesper-ai.socket` after
  `vesper-ai-models get`, and `disable --now` for off, which ends the server at once, in the middle of an answer too, and frees its memory.
- **Shut in:** upstream says that the server isn't made for input from strangers, and it will read people's
  documents. The service has no network, sees none of the person's files but the models and its own cache, no
  other drives, no microphone or camera, and none of the session's or the system's other sockets. The
  system's own programs and settings (`/usr`, `/etc`) stay readable.
- **Loaded at the first request, unloaded 60 s after the last connection ends.** The server ends one itself
  after 5 s without a question. An app that hangs up cancels its request; a load that has begun is finished,
  for the next question. One that takes nothing of its answer for a minute has given up. Models are loaded one
  after the other.
- **Memory:** before a load, 4 GiB have to stay free beside the weights and 1 GiB for the rest (an
  estimate until #191 measures it; 400 MiB for the embedding model, which was measured). If that isn't so, the
  other model goes first if nobody is using it and that is enough. Below 4 GiB while loaded, the model goes at once. The weights lie in real memory, not mapped from the file, so that
  what is free can be trusted. A model that fits the graphics card with 1 GiB to spare only needs what is beside the weights.
- **Telling people:** a request that can't be answered gets status 503 with a word for the app (`low_memory`,
  `no_model`, `failed`) and a sentence for the person. The app that asked shows it. An answer that breaks
  off in the middle was cut by one of these: asking again gives the reason.
- **Thinking off,** unless a request asks for it (`chat_template_kwargs`). To be tested with #191: that one such
  request doesn't leave it on for the next.
- **Not kept:** requests aren't logged, nor is anything the server prints, since some of its errors quote the
  request. A crash leaves no memory dump. The server keeps the last text until the model is unloaded, but no
  store of earlier ones (`--cache-ram 0`).
- Left out of the first version: a shorter context before unloading, and memory stalls (PSI) as a sign.

## Asking from the launcher

In two parts (#199): the service that asks the model (`vesper-ai-ask`), and the launcher's row.

- **The row:** with AI on, the last row under the results says "Ask AI: …" with what was typed, whether or
  not anything was found. Somebody has to go there: with the arrow keys, the pointer or a click. Enter alone
  never asks, not even when nothing was found, and results that arrive late don't take its place. Nothing is
  sent, loaded or started by typing.
- **On or off** the launcher learns from systemd when it opens (is `vesper-ai.socket` active?), without
  waiting for the reply. Off, not installed, or no reply: no row, and everything as before.
- **The answer** appears in the launcher in place of the results, as it is written, with buttons to copy it
  and to stop. Changing the text, Stop or Escape ends it at once. Only losing the keyboard doesn't: a model may
  take half a minute to load, and somebody clicks elsewhere meanwhile. Then the launcher closes as always, and
  opened again within two minutes it shows the answer, which until then is only in its memory. There is no history.
- **What the model gets:** the question, the date, and a short instruction (answer briefly, in the question's
  language, in plain text; say so when it doesn't know). No files, no earlier questions, nothing about the
  person. Below the answer it says that it was written on this computer and can be wrong.
- **Shown as plain text,** never as Markdown or HTML: Qt would load pictures named in it from the internet.
- **Screen readers** hear the row, that it is waiting, a failure, and the finished answer once, not each word.
- **Why a service between them:** QML can't talk to a Unix socket, and a program started by the launcher could
  only hand over its answer at the end. `org.vesper.Ask` on the person's session bus, in the package
  `vesper-ai`, started by the bus when it is called and gone 30 s after the last question.
  - `Ask(id, question)`. The app makes up the id, so it can stop a question before the reply is there. Up to
    2,000 characters. A new question of the same app ends its earlier one.
  - `Read(id, from) → text, next, state, reason`: what is new since `from` (0, then always `next`), at most
    ten times a second, or nothing after 10 s, well within the bus's own limit of 25 s. The states are
    `waiting` (for its turn, the model, or the first word; the server doesn't tell them apart), `answering`,
    `done`, `cut` (it got too long) and `failed`. The reason is a word (`off`, `no_model`, `low_memory`,
    `too_long`, `broken`, `failed`, and `gone` for a question it doesn't know; right after asking that means: ask once more, as does a call to `Ask` that fails at once); the sentences are the launcher's, which can be translated.
  - `Stop(id)`. A question also ends when its app leaves the bus or hasn't read for 15 s. Only the app that
    asked can read or stop. Replies go to it alone, where signals would go to everyone.
  - Turning AI off ends it. Called with AI off, it answers `off` and goes.
  - It has no network and sees none of the person's files. It does reach the session bus, through which a
    program that had taken it over could ask systemd for anything; the model's server, which reads the
    question, doesn't.
- **Not offered to everybody yet:** the file in `/usr/share/vesper/ai/uses` waits for the measurements (#191). On
  a computer with 8 GB the Basic tier would often refuse, as 6.2 GiB have to be free. Until then the row is
  there for those who ran `vesper-ai choose`.
- **To be tested:** time to the first result with AI off, on, while a model loads and during an answer; no AI
  process after typing only; AI switched off and low memory in the middle; closing before the first reply;
  late results while the row is chosen; a small and a scaled screen; a screen reader.
- **Later:** plain-language search and actions ("open the letter from May"), which need tests of their own.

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

- AI data (embeddings, tags, summaries) is stored apart from the text of documents (the vectors of search by
  meaning in a table of their own, [the plan](search-by-meaning.md)), so turning AI off or excluding a folder deletes
  the AI data, caches and pending jobs while text search keeps working. Test: a document stays findable by its text after AI is off.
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

### The test script (`tools/bench/ai-bench.py`)

One script runs the workload above, so the owner's machines and later community testers
measure the same way. Revised after Codex's critique. It reports each gate as **pass,
fail, inconclusive or unmeasured**; a route stays deferred until it has been measured.

**Where and how it runs**
- Linux x86_64 in a Plasma Wayland session, as a normal user (it refuses root); Vesper
  installed or live, or another distribution with Plasma. Python 3 standard library only;
  nothing installed system-wide.
- `--screen` (default, about 30 minutes per model and backend: 5 trials per case) for a
  first look; `--qualify` (20 trials per case, the full embedding run, separate AC and
  battery runs on laptops) for a tier decision. Only `--qualify` results can pass a gate.
- `--tier basic|standard|performance|plus` picks models from the tier table. Without it,
  the tier that `vesper-ai-tier` recommends is taken; Off is measured as Basic, noted as below its
  minimum. The tier and its source are printed and recorded. The Basic 2B and its 0.8B
  fallback, and each Plus option, are separate rows.

**Downloads**
- `tools/bench/ai-bench.pins` (committed beside the script, so a reviewed commit fixes both)
  lists each llama.cpp build (ggml-org's x86_64 CPU, Vulkan, and CUDA 12 builds with the
  matching `cudart` archive) and each model file (Hugging Face repository, revision
  commit, file name), all with SHA-256.
- Into `~/.cache/vesper-ai-bench`, locked while in use by `vesper-ai-bench.lock` next to
  it (opened without following links or truncating). After a full SHA-256 check a small
  record (digest, size, mtime, inode, device) is written beside each file; a file counts
  as verified while its record matches. The plan shown before downloading is built from
  that: a complete file without a record is hashed first, partial downloads count only
  what is left, and only planned files are ever downloaded. Free disk is checked for
  compressed plus unpacked size; a download stops as soon as it would pass the pinned size.
- Each llama.cpp build installs into its own folder named from the pins it holds
  (`llama/<tag>/<backend>-<hash>`; for CUDA the build and its runtime together). Both
  unpack into one private staging folder with Python's `data` extraction filter, a
  manifest of every file's SHA-256 is written, and the folder is published with one
  rename. The manifest is checked before each use; a folder that doesn't match is removed
  and installed again. `--clean` refuses root and deletes only the cache folder, holding
  the lock throughout.

**Backends and devices**
- Devices are listed with the pinned `llama-server --list-devices`; each run names its
  device explicitly for every tool, maps it to the device whose telemetry is read, and
  checks the load log for where the layers went. CPU runs force zero GPU offload. A run
  that fell back to another device or split unexpectedly is invalid, not slow.
- CUDA only when the NVIDIA driver meets the build's minimum and a tiny model runs on the
  GPU before any large download; otherwise CUDA is reported "unsupported" with the reason.
  `CUDA<n>` maps to nvidia-smi index n, or to the n-th entry of `CUDA_VISIBLE_DEVICES`
  when that is a list of plain indexes; UUIDs or MIG there leave the VRAM gate unmeasured.
- Experts-in-RAM runs need positive evidence in the load log: a CPU model buffer and the
  KV cache on the selected GPU.
  On the desktop, the 9B fully on the GPU and each Plus experts-in-RAM setup are separate
  results.

**What a trial measures (all on the pinned `llama-server`)**
- Server settings recorded: one slot, context 8k, threads, batch sizes, KV cache type,
  offload, sampling settings; thinking off per request in the pinned chat template
  (and a check that off, on, off leaves it off). The latency and speed gates need that
  check to pass in every pass: if it fails they fail, otherwise they are unmeasured.
- **Latency:** prompt-prefix caching off (`cache_prompt: false`). Prompts are calibrated
  to their target length after templating; the calibrated length and the server's own
  count must both be within 2 tokens of the target, or the trial is invalid. Monotonic
  time from sending the request to the first printable answer text (role-only events,
  whitespace and reasoning fields don't count), reported as "client time to first
  visible content". Three states: *resident* (model loaded); *unloaded* (new server
  process, file cache uncontrolled and labelled so: the 60 s unload case); *first use
  after boot* (a separate `--first-use` run right after a reboot, before anything touches
  the model). First use starts the server unhashed only when the file's verification
  record matches; otherwise it hashes first and reports first use unmeasured, as it also
  does for a model already read earlier in the run (the CUDA check's 0.8B). The hash
  check after the run is outside the timed part, and the server's actual prompt count is
  reported. Launch-to-ready and request-to-content are recorded separately. Both the
  512- and 2,048-token gates are reported for resident and unloaded.
- **Generation speed:** a fixed-length answer after each 512- and 2,048-token prompt,
  tokens counted by the server's tokenizer, not stream events. `llama-bench` prompt and
  generation rates are kept as diagnostics only. A separate run near a full 8k context
  checks memory: the memory gates need it valid, with memory samples taken around it, in
  every pass.
- **Memory:** sampled from before the server starts until after it exits and memory has
  recovered: `MemAvailable` (absolute; the 4 GiB floor), swap activity, memory pressure
  (`/proc/pressure/memory`), the server's `VmHWM` high-water mark; on AMD, VRAM and GTT
  used and total separately (the 680M's GPU memory is mostly GTT, system RAM, counted
  once); on NVIDIA, free device memory against the 1 GiB reserve, telling the server's
  use apart from Brave's and KWin's.
- **Statistics:** every trial saved; p95 by nearest rank (with 5 trials that is the
  slowest, so `--screen` results are at best inconclusive); generation speed as the
  median with its spread.

**Desktop smoothness**
- KWin's missed frames can't be measured by an app: a Qt `FrameAnimation` window shows
  when Qt ran, not when KWin presented. Version 1 of the script reports the compositor
  gate as **unmeasured**. Later, a small Wayland client using the presentation-time
  protocol (`wp_presentation`) measures its own surface's presentation gaps in matched
  AI-off and AI-on windows (fixed refresh rate, VRR off), reported as "surface
  smoothness" with the allowed difference set in advance.

**Embedding**
- `--screen`: 500 chunks, chunks per second, the 10,000-chunk time labelled as an
  estimate. `--qualify`: 10,000 fixed chunks through the indexing path, on AC at
  background priority (`nice`, `ionice` idle), writing results to a SQLite file; the gate
  is 2.78 chunks/s sustained over the run, with the language model unloaded first on
  16 GB machines.

**Comparable runs**
- The 10 pages are local, versioned copies served from 127.0.0.1 into a fresh Brave
  profile, waited on until loaded; testers' browsers contact no public site. Recorded:
  script, pins and page versions, Brave, Plasma, KWin, kernel, Mesa or NVIDIA driver,
  screen mode and refresh, power profile, power source (and any change during a run),
  RAM size and speed when readable, installed or live.
- Laptops: AC and battery are separate runs; backends run in alternating order, each
  after cooling to within 3 °C of the starting temperature (if cooling times out after
  15 minutes this is recorded, and that configuration can't pass its speed gates). Two
  passes of one configuration keep both passes' records, and a failure in either counts.
  `--sustained MINUTES`
  (10 for the owner's laptop) logs speed, clocks and temperatures every 30 s and reports
  the final rate beside the first. `--no-browser` runs are marked diagnostic. Brave and
  its page server are checked at the start and end of every measured block; if either
  has gone, the baseline is marked lost and those blocks can't pass.

**Quality**
- Synthetic, versioned tasks (tag suggestions, summaries, launcher requests), each with
  its rule written down first: acceptable tags, facts a summary must keep, the launcher
  intent and arguments expected. Same decoding settings for every model. Outputs go into
  a review sheet with model names hidden; the reviewer's verdict and critical errors are
  recorded. Only configurations measured valid are run, each with its placement and
  checked again for fit and offload before loading. A bigger model has to win on named
  tasks to justify its download.

**Not measured yet** (reported as unmeasured, so those options can't qualify): the
vision files, the photo tagger, Qwen4's lookup table from SSD, and the compositor gate.

**Output and privacy**
- `ai-bench-<date>/`: `results.json` and `summary.md`, both built from an allowlisted set
  of fields (no hostname, user name, serials, GPU UUIDs, paths or keys). Fields are parsed
  into known forms rather than scrubbed: versions to a version number, device and CPU
  names to plain words without path- or serial-like tokens, buffer names to known
  llama.cpp names, errors to the script's own wording plus a short error code. Server
  messages and full error text stay in a local `raw/` folder that is never packed; free
  text is still cleaned, with a path running from `/` or `~/` to the end of the text. A `.tar.gz` of the
  two reports with owner and group set to 0 and no names. The script shows exactly what
  the archive holds; nothing is uploaded.
- Hardware and driver details together can still identify a machine; the summary says
  so before the person shares it.

**Safety and clean-up**
- The server listens on 127.0.0.1 on a port it binds itself (`--port 0`; the script
  reads the port from its "listening on" log line before sending the key), with a random
  key passed through the environment (never the command line or the reports); start-up and request
  timeouts. Every process the script starts (servers, Brave, the page server) runs in its
  own process group, stopped on Ctrl-C, SIGTERM or an error; nothing else is touched.
  Stop signals are blocked while a child starts and is registered, and a group leader is
  only reaped after its group has been killed.

**Tests** (`tests/shell/ai_bench_test.sh`; no network; macOS and Debian), with fakes for
`llama-server` and `/proc` and `/sys`: parsing streamed output (first visible content,
reasoning fields ignored), token counts and settings checks, the gate states and
percentiles, VRAM/GTT/NVIDIA memory parsing, pin verification and safe extraction (bad
hash, partial file, an archive escaping its folder), device-selection checks (a fallback
is invalid), and the shared archive: sentinel user names, paths, keys and GPU UUIDs must
not appear in it or its headers. One Linux test interrupts a run and checks that every
process it started is gone.
