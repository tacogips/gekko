# Atlas sprites

Run in Gekko with the sibling Emaki clone available for the reference
atlas and GPU tests. No application sources are linked into Gekko.

```sh
mise run build:raven
sh .riela/workflows/atlas/prepare.sh
python3 -B .riela/workflows/atlas/routes.py
python3 -B ../emaki/scripts/riela_terra.py atlas
```

Astra designs. Neon reviews the design and the final implementation.
The implementation and test steps use Sonnet. The launcher can retry a
Sonnet usage limit with GPT Terra in the same checkout. Check the latest
command output in `.raven/atlas-check.log` and the final approval.
