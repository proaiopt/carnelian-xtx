# carnelian-xtx

Carnelian (android-imdad/Carnelian, vaste commit 98d0db4 (versie 2026.12.1)) met Qwen4-35B-A3B GSQ-RCO IQ3_S + DFlash2-drafter op een RX 7900 XTX, in een schone LXC. Eén regel installeert en meet alles.

## Installeren (in een SCHONE LXC, als root)

```
apt-get update -qq && apt-get install -y -qq curl ca-certificates && curl -fsSL https://raw.githubusercontent.com/proaiopt/carnelian-xtx/HEAD/install.sh | bash
```

Volgen: `tail -f /var/log/crn-install.log`. Klaar bij de regel `AUTO KLAAR`.

## Eerst op de Proxmox-host
`host/proxmox-lxc.conf` (GPU doorgeven, `lxc.prlimit.memlock: unlimited`). `host/host-check.sh [CTID]` print de juiste regels.

## Commando's (in de LXC)
`crn-status`, `crn-bench`, `crn-check`, `crn-apply`, `crn-tools`, `crn-auto`, `crn-vision-test`

## Config
`/etc/carnelian-xtx/crn.conf` (voorbeeld: `crn.conf.example`), daarna `crn-apply`.

## Wat het doet
1. toolchain, 2. gebruiker `carnelian`, 3. Carnelian op vaste commit + `.venv`, 4. ROCm 10.2.0 tarball + q4_lite-engine (gfx1100) + CPU-beeldlezer, 5. model (~39 GB, SHA-256 gecontroleerd) + DFlash2-pack, 6. run-config, service `carnelian-xtx`, rooktest.

Poort 8080 (OpenAI `/v1`, Anthropic `/v1/messages`). Context 262144.
