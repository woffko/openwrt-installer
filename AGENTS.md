# Project Instructions

## Project Memory

- Project Memory key: `woffko/openwrt-installer`.
- Project root: `/home/w0w/owrt_installer`.
- Repository: `https://github.com/woffko/openwrt-installer`.
- Use Project Memory for resume/context lookup before repeating release, ISO, QEMU, or GitHub publication work.
- Store only non-secret, verified facts. Do not store tokens, passwords, private keys, or raw credential contents.
- Local continuation notes are in `LOCAL_CONTEXT.md`; this file is ignored by Git and may mention where a credential file is located, but must not contain the token value.

## GitHub Language Policy

- Use English only in all tracked and GitHub-visible content.
- This includes source comments, documentation, commit messages, pull request
  text, issue text, release notes, screenshots containing project-authored text,
  and future planning documents.
- Preserve literal upstream text only when it is required for compatibility or
  accurate evidence; explain it in English.
- `LOCAL_CONTEXT.md` is ignored local state and is not published to GitHub.

## Current Artifacts

- Current published prerelease: `v1.0-beta.3` (runtime commit `51b7c49`, metadata `release/v1.0-beta.3-candidate.env`). The previous one is `v1.0-beta.1`.
- Current published release runtime: `v1.0-beta.3`, with embedded OpenWrt 25.12.7, the pfSense/OPNsense import with its offline package bundle, guarded `CUSTOM_BUILD`, corrected branding, negotiated GRUB graphics modes, and single-owner VGA/serial console arbitration. It is VM/QEMU validated, and its SATA steps and a pfSense import ran on one physical machine on 2026-12-24 (partial run in `PHYSICAL_X86_STORAGE_RESCUE_TEST.md`).
- Missing on hardware: NVMe, the mouse check, Safe Upgrade on a second disk, the OPNsense import, and traffic over cables. The physical schema 4 gate (SATA/NVMe compatible layout, two-cycle standard sysupgrade, Safe Upgrade, rescue, pre-ERASE power cycle) remains pending and must not be represented as passed. `main` has runtime fixes after the frozen candidate of beta.3, so the gate can only be run for a new candidate.
- Current hybrid ISO: `output/openwrt-x86-64-installer-hybrid.iso`.
- Read the current ISO checksum from `output/sha256sums.txt`; verify the published GitHub asset digest separately after upload.
- Historical `v1.0-alpha.9` candidate metadata remains under `release/`; do not move it.
- Older alpha release tags are preserved; do not move them.

## Semantic Navigation With LSP MCP

- For definitions, references, call hierarchy, type-aware navigation, and diagnostics, use the `lsp_mcpls` MCP tools first when they are configured for the project.
- Do not present `rg`, `grep`, or other lexical search as semantic proof.
- If `lsp_mcpls` is unavailable or fails, state that explicitly before using lexical search as a fallback.
- LSP MCP is project-scoped: start Codex from the enrolled project root, which must contain one portable `.lsp-mcp.toml` and one trusted project-local `.codex/config.toml`.
- Never use `/home/w0w` as one giant LSP workspace. Projects unsupported by the installed `lsp-mcp` backends must use an explicit lexical fallback.
