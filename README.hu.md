# Homelab dokumentáció

> 🇬🇧 [English version](README.md)

Jegyzetek és runbookok egy egynode-os Proxmox VE homelab üzemeltetéséből. Minden téma leírja:

- a problémát és a célokat,
- a mérlegelt lehetőségeket, és hogy miért esett a választás az egyikre,
- a pontosan használt parancsokat,
- az eredmény ellenőrzésének módját,
- és azt, ami közben elromlott.

## A lab röviden

| | |
|---|---|
| Hipervizor | Proxmox VE 9.2 (egy node) |
| Vendégek | kb. 19 unprivileged LXC konténer: Docker-stackek, játékszerverek, CI runnerek, reverse proxy, VPN, DNS |
| Tárolók | LVM-thin SATA SSD-n és NVMe SSD-n, valamint 2 × 1 TB HDD mergerfs-sel összevonva |
| Monitorozás | Uptime Kuma és Discord-csatornák az információkhoz és a riasztásokhoz |

## Témák

| Téma | Állapot | Összefoglaló |
|---|---|---|
| [Mentés és ellenőrzött visszaállítás](backup/docs/backup-and-restore.hu.md) | 🟡 2. fázis folyamatban | Éjszakai `vzdump` 9 konténerről védett HDD-célra, második példány egy másik lemezen, Uptime Kuma riasztás, és egy elszigetelt azonosítón ellenőrzőösszeggel és szolgáltatásellenőrzéssel tesztelt visszaállítás |
| [TuData (Supabase) külső mentés](backup/docs/tudata-supabase-backup.hu.md) | 🟡 Scriptek tesztelve, élesítés hátravan | Napi `pg_dump` + a `notes` bucket inkrementális szinkronja, `rclone crypt` Google Drive-ra és titkosított helyi példány, 14 napi + 8 heti, a törölt rajzok dátumozott history-ban, heti automatikus visszaállítási próba a Drive-ról, egress-figyelés a Free csomaghoz |

## Kiemelések

- **Hibatűrő mentési cél:** az `is_mountpoint` és a `create-base-path 0` opció miatt egy hiányzó lemez soha nem tölti tele a rendszerlemezt. Ezt egy eldobható tmpfs-en igazoltuk.
- **A visszaállítást teszteljük, nem feltételezzük:** minden mentést külön azonosítóra, hálózat nélkül állítunk vissza. A konfigurációs fájlok ellenőrzőösszegét, a fájlszámot, valamint a Docker és az adatbázis állapotát az élő vendéggel vetjük össze.
- **Dokumentált döntések:** a RAID, a külső USB-lemez és az azonos lemezen lévő LV lehetőségét is megvizsgáltuk, és indoklással elvetettük.
- **A csendre is riasztó monitorozás:** egyetlen Uptime Kuma push monitor jelzi a sikert, hiba esetén a megakadt lépést, és azt is, ha egy mentés el sem indult (heartbeat-időtúllépés).
- **Dokumentált hibaelhárítás:** az unprivileged konténerek UID-leképezése és a mappajogosultságok ütközése, egy nem idempotens konfigurációmódosítás, bent maradt LVM snapshotok és egy túlfoglalt thin pool.
