# Setting up a computer for working on Vesper

This takes you from a fresh computer to passing tests in a virtual machine. It works on Linux and on a Mac.
You write on your own computer; the tests run on Debian 13, the system Vesper is made from.

## 1. Install the tools

You need Git, QEMU (which runs virtual machines), about 10 GB of free disk, and 8 GB of memory: the virtual
machine takes 4 while it runs.

**Debian or Ubuntu:**

```sh
sudo apt install git curl openssh-client make python3 shellcheck qemu-system-x86 qemu-utils
sudo adduser "$USER" kvm   # then log out and in again: this makes the virtual machine fast
```

On a computer with an ARM processor, take `qemu-system-arm qemu-efi-aarch64` instead of `qemu-system-x86`.
Other kinds of Linux have the same programs under names of their own.

**Mac,** with [Homebrew](https://brew.sh):

```sh
brew install git qemu shellcheck
```

## 2. Get the code

```sh
git clone https://github.com/Kayyleb/VesperOS.git
cd VesperOS
```

To send a change, make a fork on GitHub and clone that instead.

## 3. Make the virtual machine

```sh
sh tools/vm/dev-vm.sh up      # downloads Debian 13 (about 350 MB) and starts it
sh tools/vm/dev-vm.sh setup   # installs what the tests need, once
```

It has no window and is reached only from your computer. Its files are in `~/.cache/vesper-dev-vm`.

## 4. Run the tests

```sh
sh tools/vm/dev-vm.sh test              # make lint and make test, all of them: about 15 minutes
sh tools/vm/dev-vm.sh test site gen     # only tests/shell/site_test.sh and gen_test.sh
```

This sends your files as they are now, also what you haven't committed, and runs the tests on the copy.
It ends with `dev-vm: all passed`, or stops at the first test that fails.

When you are done: `sh tools/vm/dev-vm.sh down`. The next `up` takes seconds. `delete` removes the machine.

## Which tests for which change

Run the ones in the table while you work, and all of them before you ask for a review.

| You changed | While you work | Also |
|---|---|---|
| The website | `site` | Look at it: `python3 -m http.server -d site` |
| Colors, `design/tokens.json`, `tools/gen/` | `gen` | `make gen` first, and commit what it makes |
| Settings | `settings`, `settings_qml`, `appearance` | |
| The launcher | `launcher`, `launcher_qml` | |
| Welcome | `welcome`, `welcome_qml` | |
| The browser's first start | `browser`, `browser_qml` | |
| The installer | `installer`, `install`, `dualboot` | |
| The live system | `live_session` | |
| Search (`src/vesper-search/`) | `vesper_search_unit`, `vesper_search_extract_unit`, `search_package`, `file_search_switch` | `make rust-check` in the virtual machine |
| Anything in `src/` | `packages` | `sh tools/build/new-version.sh PACKAGE "What changed"` (it says so if a package has another way), then `make deb PACKAGES=PACKAGE` |
| Something that starts by itself | `network_claims` | |
| A new file | `file_headers` | |
| Only text | | All of them, once |

`ls tests/shell` shows the rest. Each test's header says what it checks.

`make rust-check` in the virtual machine, after a `test` has sent your files:

```sh
sh tools/vm/dev-vm.sh shell
cd ~/vesper && sudo apt install rustfmt rust-clippy && make rust-check
```

## Building packages and the image

`make deb` and `make iso` need [Docker](https://docs.docker.com/get-started/get-docker/), on your own computer.
The image needs about 15 GB of disk, and is slow to build on a Mac with Apple's processors. You don't have to:
GitHub builds it for every pull request that changes more than docs or the website, starts it, and keeps pictures of it.

`make run` starts the newest image in a window.

## If something doesn't work

- **"/dev/kvm cannot be used":** you aren't in the `kvm` group yet (step 1), or virtualization is turned off in
  the computer's firmware settings.
- **"it doesn't answer":** the machine's own messages are in `~/.cache/vesper-dev-vm/console.log`. `delete` and
  then `up` makes a new one.
- **Port 2229 is taken:** put `VESPER_VM_PORT=2230` before each command.
- **A test says "SKIP":** it lacks a program; run `setup` again. Two always do on Debian 13: one needs a Mac, one an
  old Python.
- **Anything else:** open an issue. A step that is missing here is a bug in this guide.
