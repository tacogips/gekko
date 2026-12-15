# Offscreen surfaces

Run in Gekko with the sibling Bukko clone available for the reference
reader window and GPU tests. No application sources are linked into Gekko.

```sh
mise run build:raven
sh .riela/workflows/surface/prepare.sh
python3 -B .riela/workflows/surface/routes.py
python3 -B ../emaki/scripts/riela_terra.py surface
```

Astra designs. Neon reviews the design and the final implementation.
The implementation and test steps use Sonnet. The launcher can retry a
Sonnet usage limit with GPT Terra in the same checkout. Check the latest
command output in `.raven/surface-check.log` and the final approval.
