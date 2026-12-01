# llmctx

A CLI tool to store, version, and synchronize shared LLM contexts across projects using local manifests.

## Installation

Requires Zig 0.17.1 or newer.

Build and install the binary into `~/.local/bin` (ensure `~/.local/bin` is in your `PATH`):

```bash
git clone https://github.com/sirkon/llmctx
cd llmctx
zig build -Doptimize=ReleaseFast --prefix ~/.local
```

or

```bash
mise use -g zig-build:git+https://github.com/sirkon/llmctx@latest
```

You'll need to install zig build plugin first though:

```bash
mise plugin install zig-build https://github.com/deevus/mise-zig-build
```

### Shell completion

Install completion for your shell (`bash`, `zsh`, or `fish`):

```bash
llmctx completion -i zsh
```

Or print the completion script to source it manually:

```bash
llmctx completion zsh
```

## Core concepts

- **Global storage:** Versioned context files live in a central local storage under a short name and description.
- **Project manifest:** Applying a context into a repository places the context file into `.contexts/` and tracks its
  name and version in a project manifest, allowing one-command upgrades across repositories.

## Workflows

### 1. Register a new context in the storage

Save an existing Markdown file into the global storage:

```bash
llmctx create -n mailbox -d "Mailbox LLM interaction pattern" ./mailbox-iteration.md
```

Verify stored contexts:

```bash
llmctx list
```

### 2. Add contexts to a project

From the root of a target repository, inject a context by name (tab-completion lists available contexts with
descriptions):

```bash
llmctx apply mailbox
```

Commit the resulting `.contexts/` directory and manifest so collaborators and CI/agents share the exact context
versions.

### 3. Evolve a context and upgrade projects

When a context improves in one repository, publish the updated file as a new version in the global storage:

```bash
llmctx update mailbox ./.contexts/mailbox.md
```

Then, in any other repository that uses it, pull the latest versions of all manifested contexts:

```bash
llmctx upgrade
```

### 4. Maintain storage entries

Rename a context or update its description:

```bash
llmctx modify mailbox --name=mailbox-iter --description="Async letter-based design workflow"
```

Remove a context from the global storage:

```bash
llmctx delete mailbox-iter
```

## Development

```bash
zig build        # build debug binary
zig build run    # run via build system
zig build test   # run test suite
```
