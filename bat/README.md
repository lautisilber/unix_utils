Install bat manually with

```bash
cargo install --path . --locked --root "$HOME/local/bat" --release --jobs N
```

or

```bash
cargo install --locked bat --root "$HOME/local/bat" --release --jobs N
```

the ```--locked``` flag ensure the exact versions used by the developers are employed
