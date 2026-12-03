# TuData: titkosított, külső helyre kerülő Supabase-mentés Google Drive-ra

> 🇬🇧 [English version](tudata-supabase-backup.md)

**Állapot:** a scriptek és a systemd unitok elkészültek, és 2026-11-26-án tesztkörnyezetben a hibaágakkal együtt végigfutottak ([Ellenőrzés](#ellenőrzés)).
Az élesítés (LXC, Supabase-kulcsok, Google OAuth-kliens, Uptime Kuma monitor) még hátravan.
Kapcsolódó issue: #35 az alkalmazás privát trackerében.

## Tartalom

- [Környezet](#környezet)
- [Célok](#célok)
- [Döntések](#döntések)
- [Felépítés](#felépítés)
- [Megvalósítás](#megvalósítás)
- [Ellenőrzés](#ellenőrzés)
- [Visszaállítás vészhelyzetben](#visszaállítás-vészhelyzetben)
- [Felmerült problémák és megoldásuk](#felmerült-problémák-és-megoldásuk)
- [Ismert buktatók](#ismert-buktatók)
- [Következő lépések](#következő-lépések)

## Környezet

| Elem | Részletek |
|---|---|
| Alkalmazás | TuData (privát repó): NestJS + Prisma, Supabase Postgres, Supabase Auth, Supabase Storage |
| Supabase-csomag | Free: 500 MB adatbázis, 1 GB fájltároló, havi 5 GB nem cache-elt (origin) egress. A projekt egy hét inaktivitás után szünetel. |
| Adatbázis | Prisma-táblák a `public` sémában (`Profile`, `Subject`, `Topic`, `Note`, `NotePresence`), mindegyiken RLS. A felhasználók az `auth` sémában vannak. |
| Fájlok | Privát `notes` bucket, a rajzok `drawings/<noteId>.tudata.json` néven. A `Note.filePath` az objektum útvonala. |
| Amit a Supabase ment | Free csomagon a beépített mentés nem tölthető le, és a Storage-objektumokat (a rajzokat) egyik csomagban sem tartalmazza. |
| Futtató | Új, dedikált unprivileged LXC (`tudata-backup`, Debian 13) a Proxmox VE 9.2-n. A `vzdump` is menti. |
| Külső cél | Google Drive, `rclone crypt` titkosítással, saját Google OAuth-klienssel |
| Monitorozás | Discord (info- és riasztási csatorna, ugyanazok a webhookok, mint a `vzdump-hook`-nál), külön Uptime Kuma push monitor |

## Célok

1. Legyen **saját, letölthető mentés** az adatbázisról **és** a rajzokról is.
2. A külső helyen (Drive) **csak titkosított** tartalom és fájlnév legyen: a dump nevet és e-mail-címet tartalmaz.
3. A mentés **csak a jelszókezelőből** is visszaállítható legyen, az LXC nélkül is.
4. Egy **törölt vagy felülírt rajz** is visszahozható legyen, nem csak a legutóbbi állapot.
5. Riasszon a **hiba** és a **kimaradás** is: ha a job el sem indul, az Uptime Kuma jelez.
6. Kímélje a Free csomag **egress-keretét**: a bucketből csak az új vagy változott fájlokat töltse le, és mérje a saját fogyasztását.
7. A visszaállítást **rendszeresen kipróbáljuk**, mégpedig a külső (Drive) példányból.

## Döntések

| Kérdés | Lehetőség | Döntés | Indoklás |
|---|---|---|---|
| Hol fusson? | Proxmox host | ❌ | A Supabase- és Drive-kulcsok, a `pg_dump` és a Node.js ne a hipervizoron legyenek. |
| | Meglévő Docker-LXC | ❌ | Más szolgáltatásokkal közös gép, nagyobb támadási felület. |
| | GitLab CI ütemezett pipeline | ❌ | A titkok a CI-ba kerülnének, és a mentésnek nem lenne helyi példánya a `vzdump`-ban. |
| | **Dedikált unprivileged LXC** | ✅ | Kicsi, csak ez fut benne. A `vzdump` menti, így a helyi titkosított példány a HDD-re is felkerül. |
| Titkosítás | `age` a dumpra | ❌ | A bucket fájlonkénti, inkrementális szinkronjához nem illik. |
| | `restic` | ❌ | Jó eszköz, de saját tárolóformátum és zárolás. A crypt-tel a Drive-on fájlonként böngészhető és letölthető marad a mentés. |
| | **`rclone crypt`** | ✅ | Fájlonkénti titkosítás (XSalsa20-Poly1305), titkosított fájl- és mappanevek, inkrementális `sync`. Ugyanaz az eszköz tölt le a Supabase-ből és tölt fel a Drive-ra. |
| DB-felhasználó | `postgres` a `DIRECT_URL`-ből | ❌ | Írási joga is van, és a jelszava közös az alkalmazással. |
| | **`backup_reader` szerepkör** | ✅ | `pg_read_all_data` + `BYPASSRLS`: mindent olvas, semmit nem ír. Ugyanazon a session pooleren (5432) csatlakozik, mint a `DIRECT_URL`. A Supabase is ezt javasolja. |
| Dump hatóköre | Teljes adatbázis | ❌ | Benne lennének a Supabase belső sémái is, amelyek visszaállításkor jogosultsági hibákat okoznak. |
| | Csak `public` | ❌ | Kimaradna az `auth.users`, így a `Profile` sorokhoz nem tartozna bejelentkezni tudó felhasználó. |
| | **`public` + `auth` + `storage`** | ✅ | Alkalmazásadat, felhasználók és a Storage-metaadat. A `DUMP_SCHEMAS` változóval módosítható. |
| Bucket útvonala | Supabase → Drive közvetlenül | ❌ | Nem lenne helyi példány, és a `vzdump` nem kapná meg. |
| | **Supabase → helyi crypt → Drive** | ✅ | A Supabase-ből egyszer töltünk le (egress). A Drive-ra a helyi tükörből megy fel. |
| Helyi példány | Titkosítatlan | ❌ | A `vzdump`-archívumba olvasható személyes adat kerülne. |
| | **Titkosított (`lcrypt:`)** | ✅ | Ugyanazok a crypt-jelszavak, mint a Drive-on. |
| Törölt/felülírt rajz | `rclone sync` magában | ❌ | A törlés és a felülírás azonnal átkerülne a mentésbe. |
| | **`sync --backup-dir bucket/history/<futás>`** | ✅ | A felülírt vagy törölt objektum a futás dátumozott mappájába kerül (180 napig). |
| Drive-jogosultság | `scope = drive` | ❌ | A teljes Drive-hoz hozzáférne. |
| | **`scope = drive.file`** | ✅ | Csak a saját maga által létrehozott fájlokat látja (lásd az [ismert buktatókat](#ismert-buktatók)). |
| Visszaállítási próba | Havonta, kézzel (issue) | ❌ | Könnyen elmarad. |
| | **Hetente, automatikusan, a Drive-ról** | ✅ | Nem fogyaszt Supabase-egresst (a Drive-letöltés ingyenes), és kb. egy percig tart. Ez bizonyítja, hogy a külső példány is használható. |
| Ütemezés | **03:00–03:30 (véletlen késleltetés), `Persistent=true`** | ✅ | A napi `vzdump`-jobot 04:00 utánra tesszük, így a friss helyi példány is bekerül. Ha az LXC az időpontban nem futott, indulás után pótolja. |

## Felépítés

```
Supabase (Free)                         LXC tudata-backup                              Google Drive
───────────────                         ─────────────────                              ────────────
Postgres  ──pg_dump -Fc (pooler:5432)──▶ work/ (csak futás közben, utána törölve)
                                          │ ellenőrzés: pg_restore --list, sorszámok
                                          ├──▶ lcrypt: /var/backups/tudata/enc ──────▶ (vzdump → HDD)
                                          └──▶ gcrypt: ─────────────────────────────▶ tudata-backup/ (titkosítva)
Storage "notes" ──rclone sync (S3)──────▶ lcrypt:bucket/current ──rclone sync────────▶ gcrypt:bucket/current
                                          lcrypt:bucket/history/<futás>                gcrypt:bucket/history/<futás>
```

A Drive-on (visszafejtett nézetben) ez a szerkezet jön létre. A webes felületen minden fájl- és mappanév titkosítva látszik:

```
gcrypt:
├── db/daily/tudata-YYYYmmdd-HHMMSS.dump        napi dump, az utolsó 14
├── db/daily/tudata-YYYYmmdd-HHMMSS.meta.json   SHA-256, Postgres-verzió, sorszámok a dump előtt és után
├── db/weekly/tudata-YYYY-Www.dump (+ .meta.json)   ISO-hetenként az első sikeres napi dump, az utolsó 8
├── bucket/current/drawings/<noteId>.tudata.json    a bucket tükre
└── bucket/history/<YYYYmmdd-HHMMSS>/drawings/…     ebben a futásban felülírt vagy törölt objektumok, 180 napig
```

A heti példány nem vasárnaphoz kötött: az ISO-hét első sikeres futása hozza létre, így egy kimaradt nap miatt sem marad ki egy hét.

### Fájlok a repóban

| Fájl | Hova kerül | Szerep |
|---|---|---|
| [`scripts/tudata/tudata-backup.sh`](../scripts/tudata/tudata-backup.sh) | `/opt/tudata-backup/` | Napi mentés: dump, feltöltés, megőrzés, bucket, egress, értesítés |
| [`scripts/tudata/tudata-restore-test.sh`](../scripts/tudata/tudata-restore-test.sh) | `/opt/tudata-backup/` | Heti visszaállítási próba a Drive-ról |
| [`scripts/tudata/common.sh`](../scripts/tudata/common.sh) | `/opt/tudata-backup/` | Közös rész: env betöltése, Discord, Kuma, zárolás, hibakezelés |
| [`scripts/tudata/tudata-rclone`](../scripts/tudata/tudata-rclone) | `/usr/local/sbin/` | `rclone` a titkokkal betöltve, kézi böngészéshez és visszaállításhoz |
| [`scripts/tudata/systemd/`](../scripts/tudata/systemd/) | `/etc/systemd/system/` | `tudata-backup.{service,timer}`, `tudata-restore-test.{service,timer}` |
| [`scripts/tudata/tudata-backup.env.example`](../scripts/tudata/tudata-backup.env.example) | `/etc/tudata-backup.env` (600) | Az összes titok és beállítás mintája |
| [`scripts/tudata/rclone.conf.example`](../scripts/tudata/rclone.conf.example) | `/root/.config/rclone/rclone.conf` (600) | A remote-ok szerkezete, jelszavak nélkül |

## Megvalósítás

### 1. Az LXC létrehozása (Proxmox host)

```bash
pveam update
pveam available --section system | grep debian-13      # a pontos sablonnév
pveam download local debian-13-standard_<verzió>_amd64.tar.zst

pct create <CTID> local:vztmpl/debian-13-standard_<verzió>_amd64.tar.zst \
  --hostname tudata-backup --unprivileged 1 --features nesting=1 \
  --cores 1 --memory 1024 --swap 512 --rootfs nvme-data:16 \
  --net0 name=eth0,bridge=vmbr0,ip=dhcp --onboot 1 --timezone Europe/Budapest
pct start <CTID>
```

| Opció | Miért |
|---|---|
| `--unprivileged 1` | Ahogy a lab többi vendége. A scriptek a konténeren belül rootként futnak, de ez a host felé leképezett UID. |
| `--features nesting=1` | A Debian 13 systemd-je és a unitok `PrivateTmp`/`ProtectSystem` beállításai mount namespace-t használnak. |
| `--memory 1024` | A heti próbában egy ideiglenes Postgres is fut. |
| `--rootfs nvme-data:16` | A Free csomag felső korlátja (500 MB adatbázis, 1 GB fájl) mellett is elfér 22 dump, a bucket tükre és a history. |

A konténernek benne kell lennie a napi `vzdump`-jobban (ha a job „all” módban fut, automatikusan benne van).

### 2. Csomagok (az LXC-ben)

```bash
apt update
apt install -y postgresql postgresql-client rclone jq curl nodejs
systemctl disable --now postgresql      # csak a binárisok kellenek a próbához, szolgáltatás nem
psql --version; rclone version | head -1; node --version
```

A `pg_dump` főverziója nem lehet kisebb a Supabase Postgres-verziójánál. Ezt a script minden futás elején ellenőrzi, és ha a Supabase frissít, hibával leáll. Ha a Debian-csomag régebbi, a PGDG-tárolóból kell telepíteni (`postgresql-client-<verzió>` és `postgresql-<verzió>`).

### 3. Supabase: csak olvasási jogú szerepkör és S3-kulcs

SQL Editor (a jelszót a jelszókezelő generálja):

```sql
create role backup_reader with login password '<erős jelszó>' bypassrls;
grant pg_read_all_data to backup_reader;
```

- A kapcsolódási adat ugyanaz a session pooler (5432), mint a `.env.production` `DIRECT_URL`-jében, csak a felhasználó `backup_reader.<project-ref>`.
- A `BYPASSRLS` kötelező: minden TuData-táblán és az `auth.users`-en is be van kapcsolva az RLS, és a `pg_dump` RLS mellett hibával leáll ([3. probléma](#3-a-pg_dump-hibával-leáll-az-rls-miatt)).
- **Storage > S3 Configuration**: az S3-protokoll legyen engedélyezve. Az **Access keys** résznél készíts új kulcspárt, és jegyezd fel az endpointot és a régiót. Az S3-kulcs minden bucketet elér, és megkerüli az RLS-t, ezért csak szerveroldalon, a 600-as env fájlban tároljuk.

### 4. Saját Google OAuth-kliens az rclone-hoz

Az rclone közös kliens-azonosítójának kvótáját minden felhasználója megosztja, ezért sajátot használunk:

> **Ahogy beállítottuk (2026-11-26):** a meglévő 2Data Google Cloud projektben egy új, **Desktop app** típusú kliens: `Backup Client`. A `2Data Web Client` érintetlen maradt. A Drive-hozzáférést nem a projekt vagy az API-oldal szűrői adják, hanem a token: csak az a kliens fér hozzá a Drive-hoz, amelyiknek a Google-fiók tulajdonosa a `drive.file` hatókört jóváhagyta. A webes kliens ilyet nem kér. Feltétel: a projekt **In production** állapotban legyen (lásd a 4. pontot).

1. [Google Cloud Console](https://console.cloud.google.com/) → új projekt (pl. `homelab-rclone`).
2. **APIs & Services → Library**: Google Drive API → Enable.
3. **OAuth consent screen**: External, a saját címed a teszt- és a kapcsolattartó felhasználó. Scope: `.../auth/drive.file`.
4. **Publishing status: In production** (a „Publish app” gombbal). Teszt állapotban a refresh token 7 nap után lejár, és a mentés egy hét múlva csendben leállna ([ismert buktató](#ismert-buktatók)). Saját, nem ellenőrzött alkalmazásnál a bejelentkezéskor egy „Google hasn't verified this app” figyelmeztetés jelenik meg. Ezt a saját fiókoddal elfogadhatod.
5. **Credentials → Create credentials → OAuth client ID → Desktop app**. A kliens-azonosítót és a titkot (`client_id`, `client_secret`) **a jelszókezelőbe is mentsd el**: `drive.file` hatókörrel a fájlokat csak ez a kliens látja.

### 5. rclone-konfiguráció és crypt-jelszavak

**Jelszavak (egyszer):**

```bash
openssl rand -base64 33     # -> crypt password
openssl rand -base64 33     # -> crypt password2 (salt)
```

A jelszókezelőbe kerül egy „TuData backup – rclone crypt” bejegyzés, ezekkel az adatokkal:

| Mező | Érték |
|---|---|
| password | az első generált érték (nem az obscure-olt!) |
| password2 | a második generált érték |
| Beállítások | `filename_encryption = standard`, `directory_name_encryption = true` |
| Drive-útvonal | `gdrive:tudata-backup` |
| OAuth-kliens | `client_id`, `client_secret` (4. lépés) |
| Supabase | `backup_reader` jelszava, S3 access key ID és secret |

**A jelszavak nélkül a mentés nem állítható vissza.** Az `rclone obscure` csak elrejtés, bárki visszafejtheti; az env fájl ezért 600-as.

**`rclone.conf`:** a [`rclone.conf.example`](../scripts/tudata/rclone.conf.example) alapján, `/root/.config/rclone/rclone.conf`, `chmod 600`.
Ebben nincs jelszó és kulcs: azokat az rclone az `RCLONE_CONFIG_<REMOTE>_<OPCIÓ>` környezeti változókból olvassa (lásd a 6. lépést).
A Drive tokenje viszont itt van, mert az rclone frissítéskor ide írja vissza, ezért a fájl nem lehet csak olvasható.

A Drive-token egy grafikus felületű gépen (pl. a Windows PC-n, ahol telepítve van az rclone):

```powershell
rclone authorize "drive" "<client_id>" "<client_secret>"
```

A böngészős bejelentkezés után kapott JSON-t a `[gdrive]` szakasz `token =` sorába kell másolni. Utána az LXC-ben:

```bash
tudata-rclone mkdir gdrive:tudata-backup
tudata-rclone lsd gdrive:                    # látszik a tudata-backup mappa
tudata-rclone lsd supabase:notes             # a bucket listázható (S3-kulcs, endpoint, régió rendben)
```

### 6. A titkok env fájlja

A `/etc/vzdump-hook.env` mintájára:

```bash
install -m 600 -o root -g root tudata-backup.env.example /etc/tudata-backup.env
rclone obscure '<password>'      # -> RCLONE_CONFIG_GCRYPT_PASSWORD és RCLONE_CONFIG_LCRYPT_PASSWORD
rclone obscure '<password2>'     # -> ..._PASSWORD2 mindkettőnél
nano /etc/tudata-backup.env
```

| Változó | Tartalom |
|---|---|
| `PG_URL`, `PGPASSWORD` | session pooler `backup_reader.<ref>` felhasználóval, `sslmode=require`; a jelszó külön van, így nem kell URL-kódolni |
| `RCLONE_CONFIG_SUPABASE_ACCESS_KEY_ID`, `..._SECRET_ACCESS_KEY` | Supabase S3-kulcs |
| `RCLONE_CONFIG_{GCRYPT,LCRYPT}_PASSWORD{,2}` | obscure-olt crypt-jelszavak, mindkét remote-nál ugyanaz a pár |
| `DISCORD_INFO_WEBHOOK`, `DISCORD_ALERT_WEBHOOK` | ugyanazok, mint a `/etc/vzdump-hook.env`-ben |
| `KUMA_PUSH_URL` | a **saját** „TuData backup” push monitor, `?status=…` nélkül |
| `KUMA_RESTORE_PUSH_URL` | opcionális második monitor a heti próbához |

A fájl `set -a` mellett töltődik be, így a `pg_dump`/`psql` és az `rclone` is megkapja a változókat. A `tudata-rclone` wrapper ugyanígy tölti be, ezért kézi parancsoknál is működik.

### 7. Scriptek és időzítők

```bash
# a repo docs/backup/scripts/tudata mappájából (pl. scp a hostra, majd pct push <CTID> … a konténerbe)
install -d -m 755 /opt/tudata-backup
install -m 755 common.sh tudata-backup.sh tudata-restore-test.sh /opt/tudata-backup/
install -m 755 tudata-rclone /usr/local/sbin/
install -m 644 systemd/tudata-*.service systemd/tudata-*.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now tudata-backup.timer tudata-restore-test.timer
systemctl list-timers 'tudata-*'
```

| Beállítás | Miért |
|---|---|
| `Type=oneshot`, `TimeoutStartSec=2h` | Egy beragadt `rclone` vagy `pg_dump` sem fut a végtelenségig. |
| `ExecStopPost=… stop-post` | Ha a unit időtúllépés vagy kill miatt áll le, és a script nem tudott riasztani, ez küld riasztást. Ha a script már riasztott ugyanabban a futásban (`INVOCATION_ID`), nem duplikál. |
| `flock` a `/run/lock/tudata-backup.lock`-on | A mentés és a próba nem fut egyszerre. A mentés 30 percig, a próba 1 óráig vár, utána riaszt. |
| `RandomizedDelaySec`, `Persistent=true` | 03:00–03:30 között indul. Ha a konténer akkor nem futott, indulás után pótolja. |
| `Nice=10`, `IOSchedulingClass=idle`, `NoNewPrivileges`, `ProtectSystem=full`, `PrivateTmp` | Ne zavarja a többi vendéget, és ne írhasson a `/usr`, `/etc` alá. |
| `umask 077`, `trap … EXIT` | A titkosítatlan dump csak futás közben létezik egy 700-as `work/` mappában, és kilépéskor, hiba esetén is törlődik. |

### 8. Uptime Kuma

| Monitor | Típus | Heartbeat Interval | Miért |
|---|---|---|---|
| **TuData backup** | Push | 93600 s (26 óra) | Napi futás + a 30 perces szórás + tartalék. Ha egy napi futás kimarad, legkésőbb 26 órával az előző után riaszt. Ez **nem** a Proxmox-mentés monitora. |
| TuData restore test (opcionális) | Push | 691200 s (8 nap) | Heti próba + egy nap tartalék. |

A script siker esetén `status=up`, hiba esetén `status=down` értéket küld, rövid üzenettel.

### Értesítések

| Esemény | Csatorna | Tartalom |
|---|---|---|
| Sikeres mentés | Discord info + Kuma `up` | dump neve és mérete, új heti példány, sorszámok, bucket fájlszám/méret, most letöltött fájlok, history-ba került fájlok, becsült egress (futás és hónap), időtartam |
| Hiba bármelyik lépésben | Discord riasztás + Kuma `down` | **a megakadt lépés neve**, rövid leírás, a parancs kimenetének utolsó sorai (a jelszavak kitakarva) |
| Időtúllépés / kill | Discord riasztás (stop-post) | a unit eredménye (`timeout`, `signal`, …) |
| Egress a küszöb felett | Discord riasztás, havonta egyszer | a havi becslés és a keret százaléka |
| Kimaradt futás | Uptime Kuma | 26 óra heartbeat nélkül |
| Sikeres visszaállítási próba | Discord info (+ opcionális Kuma) | forrás a Drive-on, kor, SHA-256, sorszámok, a próbált rajz, a hivatkozott fájlok ellenőrzése |

### Egress-figyelés

A Free csomag kerete havi 5 GB nem cache-elt egress, és ebbe az adatbázis- és a Storage-forgalom is beleszámít. A script futásonként becsli a saját fogyasztását, és egy havi naplóba írja (`/var/lib/tudata-backup/egress-ÉÉÉÉ-HH.tsv`):

- **adatbázis:** a dumpból visszaalakított SQL mérete (`pg_restore -f - | wc -c`), ennyi adat jön át a `pg_dump`-pal;
- **bucket:** a `sync` során letöltött objektumok mérete a forráslistából. A transfer-statisztika nem használható, mert a titkosított bájtokat számolja ([2. probléma](#2-a-letöltött-bájtok-a-titkosított-méretet-mutatták));
- ha a havi összeg eléri a keret `EGRESS_WARN_PCT` százalékát (alapból 20%), havonta egyszer riaszt.

Ökölszabály: **havi egress ≈ 30 × a napi SQL-méret + az új vagy változott rajzok**. 30 MB SQL-adat felett a napi dump egymagában a keret kb. 20%-át viszi el. Ekkor érdemes a dumpot ritkítani (pl. `OnCalendar` kétnaponta) vagy szűkíteni a `DUMP_SCHEMAS` értékét. A pontos számot a Supabase **Usage** oldala mutatja, mert az alkalmazás forgalma is ebből a keretből fogy.

## Ellenőrzés

### Tesztkörnyezetben (2026-11-26)

**Környezet:** a „Supabase” egy PostgreSQL 16 volt a TuData Prisma-tábláival (`Profile`, `Subject`, `Topic`, `Note`, enumok, RLS minden táblán), egy `auth` és egy `storage` sémával, egy Supabase-stílusú RLS-szabályzattal (`TO authenticated … auth.uid()`), valamint a fenti `backup_reader` szerepkörrel. Az rclone 1.60.1 volt. Az S3 és a Drive helyén helyi mappák voltak, az `lcrypt` és a `gcrypt` valódi crypt remote-ként futott. A Discord- és a Kuma-hívásokat egy helyi HTTP-szerver fogadta.

| Eset | Elvárt | Eredmény |
|---|---|---|
| Első futás (5 profil, 8 rajz) | dump + heti példány, a bucket felmásolva | ✅ 13 KiB dump, `tudata-2026-W48` heti példány, 8 fájl, 3,5 mp, Discord info + Kuma `up` |
| Egy rajz felülírva, egy törölve, egy új | csak a változás töltődik le, a régi verziók a history-ba kerülnek | ✅ letöltve 2 fájl (34 B), a history-ba került 2 (a Drive-on a korábbi futás változásával együtt 3) |
| 20 régi napi és 12 régi heti dump előre feltöltve | 14 napi és 8 heti marad, a `.meta.json` fájlokkal együtt | ✅ mindkét példányon 14 / 8 |
| Visszaállítási próba | a sorszámok a mentéskorival egyeznek, a rajz JSON.parse-szal beolvasható | ✅ Profile 5 · Subject 2 · Topic 6 · Note 8, a rajz JSON.parse OK, 0 `pg_restore`-hiba a csonkok után ([4. probléma](#4-supabase-specifikus-szabályzatok-egy-sima-postgresben)), 2 mp |
| Hivatkozott, de a bucketből törölt rajz | figyelmeztetés, ha megvan a history-ban, és hiba, ha sehol sincs | ✅ „1 only in history” |
| A Drive-on lévő titkosított dump 4 bájtja felülírva | a próba hibát ad | ✅ riasztás: `download from Drive` (a Poly1305-hitelesítés nem engedi visszafejteni) |
| `backup_reader` `BYPASSRLS` nélkül | `pg_dump` hiba a lépés nevével | ✅ riasztás: `pg_dump`, `query would be affected by row-level security policy for table "users"` |
| Rossz DB-jelszó | pre-flight hiba | ✅ `pre-flight`, `password authentication failed` |
| A bucket hirtelen üres (rossz projekt vagy kulcs) | nem szinkronizál, riaszt | ✅ `bucket: list`, „shrank from 9 to 0 objects”, a helyi és a Drive-példány érintetlen |
| A legfrissebb Drive-dump túl régi | a próba riaszt | ✅ `find newest dump` |
| Egress a küszöb felett, két futás | egyetlen riasztás a hónapban | ✅ 1 riasztás, mindkét futásnál ⚠️ jel az infóban |
| stop-post `SERVICE_RESULT=timeout`, még nem riasztott futás | riasztás | ✅ `systemd` lépés |
| stop-post egy már riasztott futás után / sikeres futás után | nincs üzenet | ✅ |
| Titkosítatlan fájl a mentési mappában a futások után | nincs | ✅ `work/` üres, a `/var/backups/tudata` 700-as |
| `shellcheck`, `systemd-analyze verify` | hiba nélkül | ✅ |

### Élesítés után (teendő)

| # | Ellenőrzés | Parancs / hely | Elvárt eredmény |
|---|---|---|---|
| 1 | Első kézi futás | `systemctl start tudata-backup.service; journalctl -u tudata-backup -f` | Discord info, Kuma `up` |
| 2 | Csak titkosított adat a Drive-on | Drive webes felület → `tudata-backup` | csak olvashatatlan fájl- és mappanevek |
| 3 | A visszafejtett nézet | `tudata-rclone lsf -R gcrypt: \| head` | `db/daily`, `db/weekly`, `bucket/current/drawings/…` |
| 4 | Fájlszám egyezik a Supabase-ével | `tudata-rclone size supabase:notes` és `tudata-rclone size gcrypt:bucket/current` | azonos `count` |
| 5 | Kézi visszaállítási próba | `systemctl start tudata-restore-test.service` | Discord info, a sorszámok egyeznek az élő adatbázissal |
| 6 | **Visszaállítás csak a jelszókezelőből**, egy másik gépen | [C) eset](#c-az-lxc-nélkül-csak-a-jelszókezelőből) | egy rajz és egy dump visszafejthető |
| 7 | Riasztás | egyszer rossz `PGPASSWORD` az env fájlban, majd vissza | riasztás a `pre-flight` lépéssel, Kuma `down` |
| 8 | Kimaradás | Kuma: a monitor `Pending`, majd 26 óra jel nélkül `Down` | (a 26 órát nem kell kivárni: a beállított intervallumot nézd meg) |
| 9 | Egress | Supabase → Usage, egy hét után | a script havi becslése nagyságrendileg stimmel |
| 10 | `vzdump` | a következő napi job után | a konténer archívuma megvan, és tartalmazza a `/var/backups/tudata/enc` mappát |

## Visszaállítás vészhelyzetben

Minden kézi `rclone`-parancs a `tudata-rclone` wrapperrel fut (az LXC-ben), mert az tölti be a crypt-jelszavakat.

### A) Egy rajz visszahozása

```bash
tudata-rclone lsf -R gcrypt:bucket/history | grep <noteId>      # korábbi verziók futásonként
tudata-rclone copyto gcrypt:bucket/history/<futás>/drawings/<noteId>.tudata.json /root/restore/<noteId>.json
node -e 'JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))' /root/restore/<noteId>.json
tudata-rclone copyto /root/restore/<noteId>.json supabase:notes/drawings/<noteId>.tudata.json
```

A legutóbbi állapot a `gcrypt:bucket/current/…` alatt van. Az S3-kulcs írni is tud, ezért az utolsó parancs közvetlenül visszateszi a fájlt a bucketbe. A `Note` sornak ekkor már léteznie kell.

### B) Az adatbázis egy új Supabase-projektbe

> ⚠️ Ezt az utat valódi Supabase-projekten még **nem próbáltuk ki**. Az első próbát a staging-projekten (#22) kell elvégezni, és ide dokumentálni.

```bash
tudata-rclone lsf gcrypt:db/daily | tail -4
tudata-rclone copyto gcrypt:db/daily/<név>.dump /root/restore/tudata.dump
pg_restore --list /root/restore/tudata.dump | less                    # mi van benne

# 1. a felhasználók (az új projekt auth sémája már létezik, csak az adat kell)
pg_restore -d "$NEW_DIRECT_URL" --data-only --schema=auth --table=users --table=identities /root/restore/tudata.dump
# 2. az alkalmazás sémája és adatai
pg_restore -d "$NEW_DIRECT_URL" --schema=public --no-owner --no-privileges /root/restore/tudata.dump
# 3. a rajzok
tudata-rclone copy gcrypt:bucket/current newsupabase:notes --progress
```

Ezután az alkalmazás `.env.production` fájljába az új projekt adatai kerülnek, és ellenőrizni kell, hogy a `prisma migrate status` szerint nincs függő migráció.

### C) Az LXC nélkül, csak a jelszókezelőből

Bármelyik gépen, ahol fut az rclone (pl. Windows):

```bash
rclone config create gdrive drive client_id <client_id> client_secret <client_secret> scope drive.file
#   -> böngészős bejelentkezés ugyanazzal a Google-fiókkal
rclone config create gcrypt crypt remote gdrive:tudata-backup \
  filename_encryption standard directory_name_encryption true \
  password '<password>' password2 '<password2>' --obscure
rclone lsf gcrypt:db/daily
rclone copy gcrypt:db/daily/<név>.dump .
```

`drive.file` hatókörrel csak ugyanaz az OAuth-kliens látja a fájlokat, ezért kell a jelszókezelőbe mentett `client_id`. Ha az elveszett, egy új kliens `scope drive` beállítással is eléri őket. Másik lehetőség: a Drive webes felületén letöltöd a `tudata-backup` mappát, és egy `crypt` remote-ot a helyi másolatra irányítasz.

## Felmerült problémák és megoldásuk

### 1. `initdb: could not access directory … Permission denied` a visszaállítási próbában

**Ok:** az ideiglenes Postgres először a `/var/backups/tudata/work` alá került. A `/var/backups/tudata` 700-as és rooté, így a `postgres` felhasználó nem tudott átjutni rajta. Ez ugyanaz a jelenség, mint a `vzdump` 1. problémája a [Proxmox-mentésnél](backup-and-restore.hu.md#1-permission-denied-unprivileged-konténer-mentésekor).

**Megoldás:** az ideiglenes cluster a `postgres` saját könyvtárába kerül (`/var/lib/postgresql/tudata-restoretest.*`). A dump a root-only mappában marad, mert csak a rootként futó `pg_restore` olvassa, és a socketen küldi át. A mentési mappa jogosultságán nem kellett lazítani.

### 2. A letöltött bájtok a titkosított méretet mutatták

Az első futásban 8 fájl, 560 B-os bucketnél a riport 944 B letöltést írt.

**Ok:** az `rclone sync` statisztikája a cél oldalán írt bájtokat számolja. Crypt célnál ez fájlonként +48 B (fejléc és hitelesítő címke), kis fájloknál ez jelentős eltérés.

**Megoldás:** a JSON-logból a ténylegesen másolt objektumok listája (`"msg": "Copied (…)"`), a méretük pedig a Supabase-ből kapott forráslistából (`lsf --format ps`) jön. A második futás így pontosan 34 B-ot mutatott.

### 3. A `pg_dump` hibával leáll az RLS miatt

```
pg_dump: error: query failed: ERROR:  query would be affected by row-level security policy for table "users"
```

**Ok:** a `pg_dump` a saját munkamenetében kikapcsolja a sorszintű biztonságot. Ha a szerepkör nem kerülheti meg az RLS-t, a dump nem fut le, hogy ne exportáljon csendben hiányos adatot. A TuData-táblákon és az `auth.users`-en is be van kapcsolva az RLS.

**Megoldás:** a `backup_reader` szerepkör `BYPASSRLS` attribútumot kap a `pg_read_all_data` mellé. A script az ellenőrzésnél azt is nézi, hogy a dumpban van-e `auth.users` adat.

### 4. Supabase-specifikus szabályzatok egy sima Postgresben

```
pg_restore: error: could not execute query: ERROR:  role "authenticated" does not exist
Command was: CREATE POLICY "own profile" ON public."Profile" FOR SELECT TO authenticated USING ((id = auth.uid()));
```

**Ok:** a `public` séma RLS-szabályzatai Supabase-szerepkörökre (`anon`, `authenticated`, `service_role`) és az `auth.uid()` függvényre hivatkoznak. Ezek egy sima Postgresben nem léteznek.

**Megoldás:** a próba a visszaállítás előtt `NOLOGIN` csonk szerepköröket és csonk `auth.uid()`, `auth.role()`, `auth.jwt()` függvényeket hoz létre. Így a szabályzatok is visszaállnak, és a hibaszámláló 0. Ha mégis van hiba, a riport kiírja a számát. A sikert a sorszámok döntik el, nem a `pg_restore` kilépési kódja.

### 5. A history-mappák törlése nem mehet a fájlok kora szerint

Az első terv a `rclone delete --min-age 180d bucket/history` volt. Ez azonban a **fájl módosítási idejét** nézi, és a history-ba áthelyezett fájl megtartja az eredetit. Egy fél évnél régebbi, ma törölt rajz ezért a következő futásban végleg eltűnt volna.

**Megoldás:** a törlés a **mappanév** (a futás időbélyege) alapján történik. Csak a `ÉÉÉÉHHNN-ÓÓPPMM` mintájú mappákat érinti, minden mást békén hagy.

### 6. Az env fájl felülírja a parancssori változót

Egy tesztben a `PGPASSWORD=wrong ./tudata-backup.sh` sikeresen lefutott, mert az env fájl a parancssor után töltődik be, és felülírja.

**Megoldás:** ez szándékos: a titkok egyetlen forrása az env fájl. Kézi felülbírálás (pl. `MAX_BUCKET_SHRINK=500`) csak olyan változónál működik, ami az env fájlban nincs beállítva, vagy ki van kommentezve. A hangoló változók ezért kommentként szerepelnek a mintában.

## Ismert buktatók

Ezekbe a tesztkörnyezetben nem futottunk bele, de élesben számítani lehet rájuk.

| Buktató | Tünet | Teendő |
|---|---|---|
| Az OAuth consent screen „Testing” állapotban maradt | 7 nap után `invalid_grant`, `bucket: local → Drive` / `upload dump (gcrypt)` hiba | Publish app → In production, majd új token (`rclone authorize`) |
| `drive.file` hatókör | egy új OAuth-klienssel nem látszanak a régi fájlok | a jelszókezelőben tárolt `client_id`-t kell használni, vagy `scope = drive` |
| A Supabase Free projekt szünetel (egy hét inaktivitás) | `pre-flight`: nem lehet csatlakozni | a projekt újraindítása a Dashboardon. A riasztás pont erre is jó. |
| A Supabase új Postgres-főverzióra vált | `pre-flight`: „pg_dump N is older than the server” | `postgresql-client-<új>` és `postgresql-<új>` a PGDG-ből |
| Drive kuka | a törölt mentések 30 napig a kukában vannak, és foglalják a Drive-tárhelyet | kicsi mennyiség, nem kell vele foglalkozni |
| A `vzdump`-archívumban benne vannak a kulcsok | az LXC archívumából (env, `rclone.conf`) a helyi titkosított példány visszafejthető | elfogadott: a mentési mappa a hoston 700-as. A Drive-példány nincs a hoston. |
| Hiányzik a `nesting=1` | a unit `226/NAMESPACE` hibával indul | `pct set <CTID> --features nesting=1`, és az LXC újraindítása |

## Következő lépések

- [ ] Élesítés: LXC, `backup_reader`, S3-kulcs, OAuth-kliens, env, timerek (1–8. lépés)
- [ ] A crypt-jelszavak, az OAuth-kliens és a Supabase-kulcsok a jelszókezelőben ([5. lépés](#5-rclone-konfiguráció-és-crypt-jelszavak))
- [ ] Az [élesítés utáni ellenőrzések](#élesítés-után-teendő) elvégzése, a valódi mérőszámok beírása ebbe a dokumentumba
- [ ] Visszaállítás a staging-projektbe (#22), és a [B) eset](#b-az-adatbázis-egy-új-supabase-projektbe) véglegesítése
- [ ] A napi `vzdump`-job időpontja 04:00 utánra ([Proxmox-mentés, 2. fázis](backup-and-restore.hu.md#következő-lépések))
- [ ] A 2Data `README.md`-ben a „mentést a Supabase végzi” mondat javítása, és hivatkozás erre a leírásra
- [ ] Egy hónap után az egress-becslés összevetése a Supabase Usage oldalával, és ha kell, az `EGRESS_WARN_PCT` hangolása

## Hivatkozások

- [Supabase: S3 Authentication](https://supabase.com/docs/guides/storage/s3/authentication)
- [Supabase: pg_dump fails with 'query would be affected by row-level security policy'](https://supabase.com/docs/guides/troubleshooting/pg_dump-fails-with-query-would-be-affected-by-row-level-security-policy-1d5783)
- [Supabase: Manage Egress usage](https://supabase.com/docs/guides/platform/manage-your-usage/egress)
- [rclone: Crypt](https://rclone.org/crypt/) · [Google Drive](https://rclone.org/drive/) · [S3](https://rclone.org/s3/)
- [PostgreSQL: pg_dump](https://www.postgresql.org/docs/current/app-pgdump.html) · [pg_restore](https://www.postgresql.org/docs/current/app-pgrestore.html)
- [systemd.timer](https://www.freedesktop.org/software/systemd/man/latest/systemd.timer.html)
