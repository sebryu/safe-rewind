# safe-rewind marketplace

A Claude Code [plugin marketplace](https://code.claude.com/docs/en/plugin-marketplaces) hosting a single plugin: **safe-rewind**, which makes native `Esc Esc` rewind non-destructive by auto-snapshotting abandoned conversation branches into resumable sessions.

## Install

```
/plugin marketplace add sebryu/safe-rewind          # once published to GitHub
/plugin install safe-rewind@safe-rewind-marketplace
/reload-plugins
```

For local dev (skip the marketplace):

```bash
claude --plugin-dir ./plugins/safe-rewind
```

## What it does

You keep pressing `Esc Esc` exactly as before. In the background, every abandoned branch is auto-preserved as a standalone resumable session in the same project directory — so a too-far rewind never eats your work again.

See [`plugins/safe-rewind/README.md`](plugins/safe-rewind/README.md) for details, plus the bundled `/safe-rewind:recover-rewind` skill for manual after-the-fact recovery.

## Layout

```
safe-rewind/
├── .claude-plugin/
│   └── marketplace.json          ← marketplace catalog
└── plugins/
    └── safe-rewind/
        ├── .claude-plugin/
        │   └── plugin.json
        ├── hooks/
        │   ├── hooks.json        ← Stop hook wiring
        │   └── safe-rewind.sh    ← the hook script
        ├── skills/
        │   └── recover-rewind/
        │       └── SKILL.md      ← manual recovery skill
        └── README.md
```
