# Proxmox VE mentés és ellenőrzött visszaállítás

> 🇬🇧 [English version](backup-and-restore.md)

**Állapot (2026-12-03):**
- 1. fázis (kézi próba, visszaállítási ellenőrzés): kész.
- 2. fázis: kész. Az ütemezett mentés, a második lemezre másolás, az Uptime Kuma riasztás, a gazdagép konfigurációjának mentése és a heti automatikus visszaállítási teszt (első futás: 2026-12-03) működik.
- Még hátravan: napi összefoglaló Discord boton keresztül, és a vendégek költöztetése az NVMe poolra. A külső helyre kerülő mentés külön téma.

## Tartalom

- [Környezet](#környezet)
- [Célok](#célok)
- [A mentési cél kiválasztása](#a-mentési-cél-kiválasztása)
- [Megvalósítás](#megvalósítás)
- [Ellenőrzés](#ellenőrzés)
- [Ütemezett mentés, második példány és riasztás](#ütemezett-mentés-második-példány-és-riasztás)
- [Felmerült problémák és megoldásuk](#felmerült-problémák-és-megoldásuk)
- [Következő lépések](#következő-lépések)

## Környezet

| Elem | Részletek |
|---|---|
| Hipervizor | Proxmox VE 9.2, egy node |
| Vendégek | kb. 19 LXC konténer, mind unprivileged (Docker, játékszerverek, CI build/deploy, hálózat) |
| Vendégtárolók | LVM-thin egy SATA SSD-n (`local-lvm`, 130 GB) és egy NVMe SSD-n (`nvme-data`, 1 TB) |
| Nagy tároló | 2 × 1 TB SATA HDD (ext4), mergerfs-sel összevonva a médiaszolgáltatásokhoz |
| Egyéb | 2 TB-os külső USB-lemez (NTFS), személyes adatokkal |
| Monitorozás | Uptime Kuma és Discord-csatornák az információkhoz és a riasztásokhoz |

## Célok

1. A mentés **más fizikai lemezen** legyen, mint a vendégek, amelyeket véd.
2. Ha a mentési lemez nincs csatolva, a mentés **hibával álljon le**, és soha ne töltse tele csendben a rendszerlemezt.
3. Egy mentés csak akkor számít, ha a **visszaállítását kipróbáltuk**, és a visszaállított szolgáltatás működik.
4. A mentésfájlokat ne lehessen olvasni más konténerekből, amelyek ugyanazt a lemezt látják.

## A mentési cél kiválasztása

| Lehetőség | Döntés | Indoklás |
|---|---|---|
| Külső USB-lemez (NTFS) | ❌ Elvetve | A kernel `ntfs3` meghajtója jelezte, hogy a kötet `chkdsk`-t igényel. A lemezen pótolhatatlan személyes adatok egyetlen példánya van, ezért túl kockázatos rá rendszeresen több GB-ot írni az `ntfs3`-mal. |
| RAID1-szelet a két HDD-ből | ❌ Elvetve | Az ext4 partíciók mindkét lemezt kitöltik, és 73–76%-ban tele vannak. A zsugorításuk órákig tartó, leválasztott `resize2fs`-t jelentene, ami a meglévő adatokat is veszélyezteti. A RAID1 ráadásul a véletlen törlést és a sérülést is azonnal tükrözi. |
| Külön LV az NVMe poolon | ❌ Elvetve | Ugyanaz a fizikai lemez, mint a legfontosabb vendégeké, így lemezhibát nem élne túl. |
| **Külön mappa mindkét HDD-n** | ✅ Választva | Stabil, belső SATA-lemezek, elég szabad hellyel. A `vzdump` az 1. lemezre ment, egy független másolat pedig a 2. lemezre kerül (2. fázis). Egy HDD meghibásodásakor nem vész el mentés, és a RAID-del ellentétben egy hibás vagy törölt fájl nem kerül át automatikusan a másik lemezre. |

## Megvalósítás

### A tároló létrehozása

```bash
mkdir -p /mnt/disk1/pve-backup/dump
chmod 700 /mnt/disk1/pve-backup

pvesm add dir backup-disk1 \
  --path /mnt/disk1/pve-backup \
  --content backup \
  --is_mountpoint /mnt/disk1 \
  --create-base-path 0 \
  --prune-backups keep-last=3
```

| Opció | Miért |
|---|---|
| `--is_mountpoint /mnt/disk1` | A Proxmox csak akkor tekinti a tárolót elérhetőnek, ha a lemez tényleg csatolva van. Hiányzó lemeznél hibát ad, és nem ír a rendszerlemezre. A csatolási pontot ellenőrzi, a mentések pedig egy almappába kerülnek. |
| `--create-base-path 0` | A Proxmox soha nem hozza létre a mentési mappát magától, így az nem jöhet létre a rendszerlemezen egy le nem csatolt csatolási pont alatt. |
| `chmod 700` | Az egyik konténer a teljes médiapoolt bind mounttal látja. A 700-as jogosultság miatt abból a konténerből a mentések nem olvashatók. |

### Ideiglenes mappa unprivileged konténerekhez

Az `/etc/vzdump.conf` fájlba bekerült sor:

```
tmpdir: /var/tmp
```

Az okát az [1. probléma](#1-permission-denied-unprivileged-konténer-mentésekor) írja le.

## Ellenőrzés

### 1. A csatolási pont védelme

A védelmet egy eldobható `tmpfs`-en teszteltük, nem egy használatban lévő lemez leválasztásával:

```bash
mount -t tmpfs -o size=10M tmpfs /mnt/fake-mp
mkdir -p /mnt/fake-mp/pve-backup
pvesm add dir test-mp --path /mnt/fake-mp/pve-backup --content backup \
  --is_mountpoint /mnt/fake-mp --create-base-path 0
umount /mnt/fake-mp
vzdump 115 --storage test-mp --mode snapshot; echo "exit: $?"
```

| Ellenőrzés | Eredmény |
|---|---|
| A tároló állapota csatolva | `active` |
| A tároló állapota lecsatolás után | `inactive` |
| A `vzdump` kilépési kódja | `255` (a várt hiba) |
| Rendszerlemezre írt fájlok | nincsenek |

### 2. Futó konténer mentése

Az első tesztvendég egy nem kritikus, futó játékszerver-konténer volt (Docker és adatbázis).

```bash
vzdump 115 --storage backup-disk1 --mode snapshot --compress zstd
```

| Mérőszám | Érték |
|---|---|
| Beolvasott adat | 6.2 GiB |
| Archívum mérete (zstd) | 2.5 GB (kb. 40%) |
| Időtartam | 1 perc 28 mp (73 MiB/s, HDD-re) |
| Vendég leállása | nincs (LVM-thin snapshot mód) |

### 3. Visszaállítás egy elszigetelt tesztazonosítóra

```bash
zstd -t "$ARCHIVE"                                   # archívum épsége
pct restore 9115 "$ARCHIVE" --storage nvme-data --unprivileged 1
pct set 9115 --delete net0 --hostname fivem-restoretest --onboot 0
pct start 9115
```

A visszaállított konténer megtartja az eredeti fix IP- és MAC-címet, ezért a hálózati kártyáját **az első indítás előtt töröltük**. Így nem ütközik az élő vendéggel.

| Ellenőrzés | Eredmény |
|---|---|
| Archívum épsége (`zstd -t`) | rendben |
| Visszaállítás sebessége | 257 MiB/s (kb. 25 mp) |
| `systemctl is-system-running` | `running` |
| Konfigurációs fájl ellenőrzőösszege az élőhöz képest | azonos (md5) |
| Alkalmazásfájlok | mindkettőn 2.1 GB, a fájlszám eltérése 1 |
| Belső Docker-konténerek | mindkettő elindult, az adatbázis `healthy` |

Az adatbázis futás közben készült mentésből is épen jött vissza. Ez igazolja, hogy a snapshot módú mentés ennél a szolgáltatásnál használható.

## Ütemezett mentés, második példány és riasztás

### A mentési feladat

```bash
pvesh create /cluster/backup --id daily-lxc --schedule '04:00' \
  --storage backup-disk1 --vmid 100,104,105,111,113,114,115,116,118 \
  --mode snapshot --compress zstd --script /usr/local/bin/vzdump-hook.sh \
  --notes-template '{{guestname}}' --enabled 1
```

- **Mit ment:** a 9 futó konténert. Az adataik kb. 163 GB-ot tesznek ki, így egy futás becslés szerint kb. 65 GB archívumot ad, kb. 40 perc alatt.
- **Megőrzés:** `keep-daily=2,keep-weekly=1` mindkét mentési lemezen.
- **Bind mountok:** az egyik konténer médiapool bind mountját a `vzdump` kihagyja, így a filmek nem kerülnek a mentésbe.

### Második példány

Egy második directory tároló (`backup-disk2`) a másik HDD-re mutat. Ugyanazokkal az `is_mountpoint`, `create-base-path 0` és `chmod 700` beállításokkal készült, mint az első.

### Hook szkript

A [`../scripts/vzdump-hook.sh`](../scripts/vzdump-hook.sh) a mentési feladathoz van rendelve, és a `vzdump` minden fázisában lefut:

| Fázis | Művelet |
|---|---|
| `job-start` | Nullázza a futás állapotát. Előzetes ellenőrzés: csatolva van-e az 1. lemez, és van-e rajta legalább 40 GB szabad hely. Ha nincs, nem 0-s kóddal kilép, és ezzel a teljes mentést leállítja. |
| `backup-end` / `backup-abort` | Feljegyzi minden archívumot és a méretét, illetve minden sikertelen vendéget. |
| `job-end` | Ha bármelyik vendég mentése hibás volt, hibát jelez. Ha nem, ellenőrzi, hogy a 2. lemez csatolva van-e és van-e rajta hely, átmásolja az új archívumokat (`rsync --ignore-existing`), majd a 2. lemezen is lefuttatja a tároló megőrzési szabályát. |
| `job-abort` | Hibát jelez, hacsak az előzetes ellenőrzés már nem tette meg. |

**A másolásban szándékosan nincs `--delete`:** egy fájl, amely eltűnik az 1. lemezről, ne tűnjön el a 2. lemezről is.

### Riasztás az Uptime Kumán keresztül

Minden értesítés egyetlen Uptime Kuma **push monitoron** keresztül megy, és a Kuma Discord-integrációja formázza őket.

| Helyzet | Jelzés |
|---|---|
| Siker | `status=up`, üzenet a vendégek számával, a teljes mérettel, az időtartammal és a két lemez szabad helyével |
| Hiba | `status=down`, üzenet a megakadt lépéssel (például `copy to second disk: /mnt/disk2 is not mounted`) |
| Nem volt futás (leállt gép, el nem indult mentés, összeomlott hook) | 26 órán belül nem érkezik push, ezért a Kuma magától riaszt |

**Miért egy monitor, és nem külön „info” és „alert”:** a Kuma csak állapotváltáskor értesít. Egy monitor, amely minden nap `up` jelzést kap, csak az első sikerről szólna. A napi összefoglaló a monitor heartbeat-előzményeiben marad meg, és egy tervezett Discord bot fogja kiírni az info csatornába.

A webhook nélküli megoldás miatt a szkript egyetlen titka, a push URL, az `/etc/vzdump-hook.env` fájlban van (600-as jogosultság). Ez a fájl nem kerül gitbe.

### A hook tesztje

```bash
vzdump 115 --storage backup-disk1 --mode snapshot --compress zstd \
  --script /usr/local/bin/vzdump-hook.sh
```

| Ellenőrzés | Eredmény |
|---|---|
| Archívum az 1. lemezen | ✅ 2.5 GB, a megőrzési szabály törölte a régebbi próbamentést |
| Másolat a 2. lemezen | ✅ archívum és napló, a megőrzési szabály lefutott |
| Uptime Kuma | ✅ a push megérkezett, a helyreállási értesítés kiment Discordra |

### Automatikus visszaállítási teszt

A [`../scripts/pve-restore-test.sh`](../scripts/pve-restore-test.sh) ütemezetten megismétli a [kézi visszaállítási ellenőrzést](#3-visszaállítás-egy-elszigetelt-tesztazonosítóra), minden vasárnap, az éjszakai mentés után ([service](../scripts/systemd/pve-restore-test.service), [timer](../scripts/systemd/pve-restore-test.timer)).

| Lépés | Mit ellenőriz | Mikor hibázik |
|---|---|---|
| Előzetes ellenőrzés | zárolófájl, az 1. lemez csatolva, a céltároló aktív, nem fut `vzdump` | ha bármelyik nem teljesül |
| Archívum | a `RESTORE_GUESTS` minden vendégének legújabb archívuma, majd `zstd -t` | 36 óránál régebbi, vagy sérült |
| Visszaállítás | `pct restore` a `9000 + vendégazonosító` tesztazonosítóra a `nvme-data` tárolón, `restoretest` címkével | visszaállítási hiba |
| Elszigetelés | minden `netN` és `mpN` sor törlődik az első indítás előtt | ha valamelyik megmaradt |
| Indulás | `systemctl is-system-running` 60 másodpercen belül | nem `running` (a `degraded` csak figyelmeztetés) |
| Ellenőrzőösszeg | a `CHECK_FILES_<id>` fájlok az élő vendéghez képest | eltér, kivéve ha az élő fájl a mentés után változott |
| Fájlszám | a `CHECK_DIRS_<id>` mappák az élő vendéghez képest | több mint 5% hiányzik |
| Docker | a konténerek nevei az élő vendéghez képest | eltérő a halmaz (a futók számát csak jelenti) |
| Takarítás | leállítás és `pct destroy --purge` | `restoretest` címke nélküli vendéghez soha nem nyúl |

**Miért törlődnek a bind mountok is:** az egyik konténerbe a médiapool bind mountként van csatolva. Egy visszaállított példány ezzel a csatolással a valódi médiafájlokon indítaná el a szolgáltatásait.

**Miért kell a címke:** a script csak `restoretest` címkéjű vendéget töröl. Egy valódi vendég, amelyik véletlenül 9xxx azonosítót kapott, sosem törlődik.

Az eredmény egy **külön** Uptime Kuma push monitorra megy (heartbeat 8 nap, minden hibánál újraértesít), és opcionálisan Discordra. **Miért heti és nem havi:** az Uptime Kuma nagyjából 24 napnál hosszabb heartbeat-intervallumot nem fogad el, így egy havi futásnál nem lehetne riasztani, ha elmarad. Egy kis vendég egy percen belül visszaáll, ezért a heti futás alig kerül valamibe. Beállítások: [`pve-restore-test.env.example`](../scripts/pve-restore-test.env.example).

```bash
install -m 755 pve-restore-test.sh /usr/local/bin/
install -m 600 pve-restore-test.env.example /etc/pve-restore-test.env   # utána kitölteni
cp systemd/pve-restore-test.{service,timer} /etc/systemd/system/
systemctl daemon-reload
systemctl start pve-restore-test.service && journalctl -u pve-restore-test -n 30 --no-pager
systemctl enable --now pve-restore-test.timer
```

A scriptet `shellcheck`-kel ellenőriztük, és helyettesítő `pct`/`pvesm` parancsokkal lefuttattuk (sikeres eset, illetve egy ellenőrzőösszeg-eltérés, ami hibát jelez, és a tesztvendéget így is törli).

**Első valódi futás a hoston (2026-12-03), 115-ös vendég:**

| Ellenőrzés | Eredmény |
|---|---|
| Visszaállítás a 9115-re | ✅ 28 mp |
| Indulás | ✅ `systemctl is-system-running` = `running` |
| Konfiguráció ellenőrzőösszege az élőhöz képest | ✅ azonos |
| `/opt/fivem-server` fájlszáma | ✅ 34 253 visszaállítva, 34 252 élő |
| Docker-konténerek | ✅ ugyanaz a 4 név, ebből 1 fut (nincs hálózat, lásd lent) |
| Takarítás | ✅ a 9115 leállítva és törölve, semmi nem maradt bent |
| Teljes futás | kb. 1,5 perc, utána a heti időzítő bekapcsolva |

**Nyitott kérdés:** az ellenőrzéskor a 4 Docker-konténerből csak 1 futott. A tesztvendégnek nincs hálózata, és az ellenőrzés indulás után csak 10 mp-et vár, ezért a futók számát a script jelenti, de nem értékeli. Egy későbbi változat adhatna a tesztvendégnek egy kifelé nem kapcsolódó, elszigetelt bridge-et, és megvárhatná a konténerek health checkjeit.

## Felmerült problémák és megoldásuk

### 1. Permission denied unprivileged konténer mentésekor

```
tar: /mnt/disk1/pve-backup/dump/vzdump-lxc-115-….tmp: Cannot open: Permission denied
```

**Ok:** unprivileged konténernél a `vzdump` a `tar`-t user namespace-ben, a leképezett UID-vel (100000) futtatja. Az ideiglenes mappa alapból a dump mappán belül jön létre, de a `chmod 700`-as szülőmappán a leképezett felhasználó nem tudott átjutni.

**Megoldás:** az ideiglenes fájlok áthelyezése a `tmpdir: /var/tmp` beállítással az `/etc/vzdump.conf` fájlban. A mentési mappa maradhat 700-as, és a rendszerlemezre csak néhány KB konfigurációs fájl kerül átmenetileg.

### 2. Egy idempotensnek szánt konfigurációmódosítás, ami nem csinált semmit

A `grep -n tmpdir /etc/vzdump.conf || echo 'tmpdir: /var/tmp' >> /etc/vzdump.conf`
parancs illeszkedett a kikommentezett alapértelmezett `#tmpdir: DIR` sorra, így a beállítás nem került be.

**Megoldás:** a minta horgonyzása: `grep '^tmpdir'`. Ha egy beállítás meglétét ellenőrizzük, csak az aktív sorokra illesszünk, a kommentekre ne.

### 3. Bent maradt LVM snapshot egy sikertelen futás után

A sikertelen mentés után a `snap_vm-115-disk-0_vzdump` snapshot ott maradt. A következő futás felismerte és automatikusan törölte (`found old vzdump snapshot (force removal)`), így nem kellett kézzel takarítani.

### 4. Hamis „down” közvetlenül a push monitor létrehozása után

Az új Kuma monitor 15 perccel az első próba push előtt pirosra váltott, majd helyreállási értesítést küldött. A monitor az alapértelmezett, rövid heartbeat-intervallummal indult. Az intervallumot még az első push előtt 26 órára (`93600` mp) kell állítani, különben a monitor az éjszakai futások között percenként riaszt.

### 5. Csendben elmaradt értesítések a push URL cseréje után

Több éjszakán át lefutott a mentés és a másolás a 2. lemezre, de az Uptime Kuma nem küldött semmit. Az `/etc/vzdump-hook.env` fájlban lévő push token egy soha el nem mentett monitorbeállításhoz tartozott, ezért minden push 404-es választ kapott. A hook csak a journalba írta be, hogy `Uptime Kuma push failed`.

**Megoldás:** a monitor elmentése a Kumában, az elmentett push URL beírása az env fájlba, és tesztelés `curl`-lel. Utána kézzel küldött `status=down` és `status=up` jelzéssel ellenőriztük, hogy a riasztás tényleg eljut-e a Discordra.

**Tanulság:** egy riasztási végpont módosítása után a végpontot és a teljes riasztási láncot is tesztelni kell. Az a riasztás, amely nem tud kimenni, csendben hibázik.

### 6. Túlfoglalt thin pool (későbbi feladat)

Minden snapshotnál figyelmeztetés jelezte, hogy a `local-lvm` thin pool túl van foglalva (294 GiB virtuális kötet egy 130 GiB-os poolon, 70%-os telítettség mellett). Ha a pool betelne, az összes rajta lévő vendég leállna. A terv: az összes vendég költöztetése az 1 TB-os NVMe poolra, **miután** a mentések elkészültek.

## Következő lépések

- [x] Ütemezett napi mentés `keep-daily` / `keep-weekly` megőrzéssel
- [x] Független másolat a második HDD-re (`rsync` minden mentés után)
- [x] Riasztás Uptime Kuma push monitorral (hiba, elmaradt futás, helyreállás)
- [x] A megőrzés méretezése a valós éjszakai archívumméretek alapján
- [x] Heti automatikus visszaállítási teszt (systemd timer): előzetes ellenőrzések, zárolófájl, visszaállítás elszigetelt azonosítóra, működési ellenőrzés, csak a saját tesztvendég eltakarítása
- [ ] Napi összefoglaló a Discord info-csatornájába a tervezett Discord bottal
- [x] Külön mentés a gazdagép konfigurációjáról (`/etc/pve`, hálózat, `/etc/fstab`, saját szkriptek)
- [ ] Titkosított, külső helyre (off-site) kerülő mentés a felhőben futó alkalmazás adatbázisáról és fájltárolójáról (`pg_dump` + `rclone crypt`): külön téma, [TuData Supabase-mentés](tudata-supabase-backup.hu.md) (scriptek tesztelve, élesítés hátravan)
- [x] A napi `vzdump`-job 04:00 utánra ütemezése, hogy a TuData-mentés LXC-je a 03:00–03:30-as futása után kerüljön bele
- [ ] A vendégek költöztetése a `local-lvm`-ről az NVMe poolra

## Hivatkozások

- [Proxmox VE: Mentés és visszaállítás](https://pve.proxmox.com/pve-docs/chapter-vzdump.html)
- [Proxmox VE: Directory tároló](https://pve.proxmox.com/pve-docs/pve-storage-dir.html)
