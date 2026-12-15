# Shared image painter

Run in Gekko with the sibling Emaki clone available for the reference
reader, cache and GPU tests. No application sources are linked into Gekko.

```sh
mise run build:raven
sh .riela/workflows/images/prepare.sh
python3 -B .riela/workflows/images/routes.py
python3 -B ../emaki/scripts/riela_terra.py images
```

Astra designs. Neon reviews the design and the final implementation.
The implementation and test steps use Sonnet. The launcher can retry a
Sonnet usage limit with GPT Terra in the same checkout. Check the latest
command output in `.raven/images-check.log` and the final approval.
