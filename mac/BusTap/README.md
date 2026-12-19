# BusTap – macOS CAN monitor (příjem + cyklické vysílání)

Dřív „CANView“. Přejmenováno 2026-12-18, protože CANView je komerční produkt. UI je v angličtině.
Cesta dat: `VN1640A → vn1640d → vcan0..3 → socketcand :29536 (VM ubuntu) → BusTap`.

## Spuštění
- `mac/BusTap/BusTap <verze>.app` (dvojklik). Při prvním spuštění povol dotaz **„Local Network / Místní síť“**, jinak se aplikace nepřipojí.
- Zaškrtni kanály CH1–CH4 (CH n = vcan(n-1) ve VM) a klikni na **Connect**. Kanály se dají měnit jen v odpojeném stavu.
- `open BusTap <verze>.app --args --connect` se po spuštění rovnou připojí.
- Sestavení: `./build-app.sh` (jen Command Line Tools, build v `~/Library/Caches/bustap-build`). Když BusTap běží, nová verze se uloží vedle jako `BusTap-update.app`.

## Funkce
- Příjem z více kanálů najednou. Sloupce: **Ch** (kanál), **Dir** (Rx/Tx), čas, ID, typ, délka, bajty 0–7 a poznámka (název TX řádku).
- Filtr Rx+Tx / Rx / Tx, hledání podle ID, dat nebo názvu, HEX/DEC, „Δt per ID“ (perioda daného ID na kanálu), autoscroll, uložení ve formátu candump.
- Vysílání: každý řádek má **Channel**, interval, ID, EXT, data a název. Zaškrtnutím ∞ se spustí cyklus, **Send** pošle rámec jednou. Stejné ID smí běžet na různých kanálech, na jednom kanálu jen jednou.

## Rychlost kanálů (bitrate)
- U každého kanálu v horní liště je rychlost, se kterou běží vn1640d ve VM (např. `CH2 500k`). Šedě a s „(off)“ je kanál, který démon nespustil, nebo nastavená hodnota, když vn1640d neběží. „LO“ = listen-only.
- **Bitrate…** otevře nastavení: pro každý kanál běžící hodnota, nová rychlost (10k–1M, co umí vn1640d) a listen-only. **Apply & Restart vn1640d** po potvrzení přepíše `VN1640D_ARGS` v `/etc/default/vn1640d` a restartuje službu. vn1640d za běhu rychlost změnit neumí, proto na pár sekund vypadnou všechny kanály. Cyklické úlohy na vcan běží dál.
- Ovládá se přes `ssh ubuntu@orb` (OrbStack, `sudo -n` ve VM). Cíl ssh se dá změnit v dialogu.
- **CAN FD** je v dialogu připravené, ale vypnuté. Potřebuje CANpiggy s FD a podporu FD ve vn1640d/vectord (datová rychlost, BRS).
- Ověřeno: parsování a sestavení parametrů (testy), čtení stavu z VM. Zápis jsem vyzkoušel nanečisto na kopii souboru ve VM. Skutečný restart démona jsem kvůli běžícímu testu VN1640A nespouštěl.

## Soubory
- **Trace pro CANoe:** tlačítko *Save ASC…* nebo menu CAN › *Save Trace as Vector ASC…* (⌘S) uloží celý záznam jako `.asc` (Vector ASCII log). Kanál 1 = CH1/vcan0, Rx/Tx podle sloupce Dir, rozšířené ID s příponou `x`, chybové rámce jako `ErrorFrame`. Časy jsou relativní od prvního rámce. Formát odpovídá ASC writeru python-can a ověřený je čtečkou python-can 4.6.1 (ve VM). V samotném CANoe jsem soubor zatím neotevřel.
- **candump log:** menu CAN › *Save Trace as candump Log…* (přehrání `canplayer` ve VM).
- **Vysílací zprávy:** v sekci Transmit *Open…* / *Save…*, v menu i *Append Transmit List…* (přidá řádky k existujícím). Soubor je JSON (`{"format":"bustap-tx-list","version":1,"rows":[…]}`) s položkami `channel` (0 = CH1), `intervalMs`, `canID`, `ext`, `data`, `name`. Ručně psané pole řádků `[{"canID":"7DF","data":"02 01 00"}]` se načte také. Po načtení se nic nevysílá samo, cykly se zapínají ručně.
- BLF (binární formát Vectoru) zatím není.

## Jak se pozná Tx
Přes socketcand nejde rozlišit, kdo rámec do vcan zapsal: vn1640d (příjem ze sběrnice) i BCM aplikace jsou lokální zápisy.
BusTap proto označí jako **Tx** rámec, který na daném kanálu odpovídá jeho vlastní běžící cyklické úloze (stejné ID, EXT i data) nebo jednorázovému odeslání (do 2 s).
Omezení: když jiný uzel na sběrnici pošle na stejném kanálu stejné ID se stejnými daty, označí se také jako Tx. Rámce poslané jiným programem (např. `cansend` ve VM) se ukážou jako Rx.
Tx znamená „aplikace ho poslala do vcan“. Neznamená, že ho sběrnice potvrdila (ACK); to umí až vectord s TX_ACK.

## Ověřeno 2026-12-18 (izolovaný vcan8/vcan9, bez HW)
`BusTap --selftest host port chA chB` → vše OK: 2 kanály, stejné ID na dvou kanálech, duplicita odmítnuta, Tx správně u cyklických i jednorázových rámců, cizí rámce 0x555 (cangen) během Tx všechny jako Rx, filtry Rx/Tx, změna dat za běhu, Stop All, konec cyklů po odpojení. Testy 8/8 (parser, ASC, seznam vysílání, parametry vn1640d).
Selftest **vysílá** – pouštěj ho jen na vcan nenapojeném na skutečnou sběrnici (vlastní socketcand na jiném portu).

## Časování cyklu ve VM (zjištění)
Perioda 20 ms vyšla v 01:58 na 20,03 ms průměr, ve 02:30–02:35 na 21,7 až 26,7 ms průměr (max. 30 ms).
`time.sleep` ve VM se zpožďuje o 1–4 ms (u 1, 5, 20 i 100 ms), VM přitom nebyla zatížená. Jde o vlastnost OrbStack VM, ne o aplikaci.
Na přesné cykly to nestačí, je potřeba to vyřešit (vectord, nastavení VM, případně plánování přímo ve VN1640A).

## Omezení socketcand 0.6.1
RTR rámce nepřijímá ani neposílá. Bitrate nastavuje vn1640d. HW časové značky ani chybové čítače nemá.

## Název interfacu a více interfaců

- Dialog **Bitrate…** nahoře ukazuje, který Vector interface je přemostěný na CH1–CH4 (typ, USB port ve VM), a vypisuje i další připojené Vector interfacy oranžově jako „not bridged“. Totéž je v tooltipu u CH1–CH4.
- Párování: `vn1640d` loguje `opening <bus>-<devnum>:0`, BusTap to porovná s `busnum-devnum` ze sysfs.
- Sériové číslo zatím není: USB deskriptor VN1640A/VN5620 je prázdný, číslo by musel vyčíst démon z firmwaru.
- Dnes `vn1640d` přemosťuje jen první nalezený VN1640A na vcan0..3. Další zařízení (druhý VN1640A, VN5620 …) BusTap jen vypíše, kanály pro ně nejsou.
- Kanály v BusTapu (od zdrojů po 0.7.7): CH1–CH4 = VN1640A (vcan0..3, vn1640d), PEAK = PCAN-USB (vcan4, pcand), VN7610 (vcan5, vn7610d), VN5620 (vcan6, vn5620d), 7600/1–7600/3 = VN7600 CAN1–CAN3 (vcan7..9, vn7600d, stav z `/run/vector/vn7600-vcan7.json`). Démony VN7610/VN5620/VN7600 BusTap jen čte, nerestartuje je.
- Pro více interfaců je potřeba: instance démona na zařízení (výběr podle portu/sériového čísla), vlastní blok vcan (např. vcan4..7), a soubor s mapou kanálů (vcan → typ, S/N, HW kanál), ze kterého BusTap udělá názvy „VN1640A #sn CH1“.

## Verze

- Každé `./build-app.sh` zvýší poslední číslo ve `VERSION` (0.7.1, 0.7.2 …; `NO_BUMP=1` ponechá) a verze je v názvu bundlu `BusTap 0.7.x.app`, v Info.plist a v titulku okna.
- Starší bundly skript smaže (běžící ponechá) a upozorní, když běží starší BusTap – macOS by novou verzi nespustil, jen přepnul na běžící.

## E2E (AUTOSAR) u vysílaných zpráv

- Sloupec **E2E** v tabulce vysílání otevře nastavení: Profile 1, 2, 5, 11, 22, Data ID (P1/P5/P11) nebo DataIDList 16 bajtů (P2/P22 – VW), režim Data ID (P1: BOTH/ALT/LOW/NIBBLE, P11: BOTH/NIBBLE), bajt hlavičky. Náhled ukazuje rámce pro counter 0, 1, 2 … max.
- Rozložení: P1/P11/P2/P22 CRC v bajtu *o*, counter v dolním nibblu bajtu *o+1* (P1/P11 0–14, P2/P22 0–15; NIBBLE dá nibble Data ID do horního nibblu); P5 CRC16 v *o*,*o+1* (nižší bajt první), counter 8 bit v *o+2*.
- CRC: P1/P11 CRC8 0x1D (start 0x00), P2/P22 CRC8H2F 0x2F (init/xor 0xFF), P5 CRC16 0x1021 (init 0xFFFF). Ověřeno testovacími vektory z Python `autosar-e2e` (P01, P02, P05, P11) a Rust `autosar-e2e` 1.0.0 (P22) – `Tests/BusTapTests/E2ETests.swift`.
- Cyklické vysílání: celý cyklus counteru (15/16/256 rámců) se spočítá v BusTapu a pošle do VM jako jeden CAN_BCM TX_SETUP s více rámci; jádro VM pak posílá další rámec v každém intervalu. Dělá to malý Python pomocník (`SequenceSender.swift`), který běží přes ssh (`sshTarget`), nic se do VM neinstaluje a skončí při Disconnect/ukončení BusTapu (jádro pak cykly zruší). Jednorázové Send počítá counter per řádek.
- Selftest (izolovaný vcan8/9) ověřuje: všechny E2E rámce Tx, CRC odpovídá counteru, counter 0…14 bez mezer, stop, one-shot 0 a 1, konec po odpojení.

## XCP / CCP (A2L)

- Menu **CAN → XCP / CCP Measurement…** (⇧⌘M): načti A2L, vyber kanál, zkontroluj CAN ID (STD/EXT), interval, zaškrtni veličiny, **Start**. BusTap pošle CONNECT a pak v každém intervalu čte veličiny přes SHORT_UPLOAD (XCP) / SHORT_UP (CCP); když je ECU nezná nebo neodpoví, přepne na SET_MTA + UPLOAD. Stop pošle DISCONNECT. Hodnoty se přepočítají podle COMPU_METHOD (IDENTICAL, LINEAR, RAT_FUNC lineární, TAB_VERB).
- Tracer: rámce master/slave ID z A2L mají ve sloupci Notes název příkazu / odpovědi (RES, ERR + kód, EV, DAQ, CCP CRM + návratový kód), u SHORT_UPLOAD i jméno a hodnotu veličiny.
- Seed & key se nepočítá (DLL z A2L jsou pro Windows). Zamčená ECU se ohlásí („ECU is locked … seed & key is needed“).
- Vzorky `samples/`: XCP – CAN_ID 0x40000111/0x40000222 mají nastavený bit 30 (v XCP on CAN značí EXT jen bit 31) → bere se STD 0x111/0x222, přepínač EXT v okně; XCP_ON_CAN je CAN FD (MAX_DLC 64), BusTap posílá klasické 8bajtové rámce. CCP – CRO 0x0CF12504 EXT, DTO 0x0CF1242B EXT, stanice 0x0500, Motorola.
- Omezení: veličiny jen do 7 B (XCP) / 5 B (CCP) – 64bit typy ne; DAQ (měření řízené ECU) zatím ne, jen dotazování.
- **Simulovaná ECU** pro test bez skutečné ECU: `tools/ecu_sim.py` (XCP i CCP slave, běží ve VM na izolovaném vcan, ne na vcan0..3), volby `--no-short`, `--locked`, `--motorola`, paměť `--mem ADRESA=BAJTY`. Ověřeno (`BusTap --caltest host port ch soubor.a2l Jméno=raw …`) na vcan8 + socketcand :29599: XCP a CCP čtení všech hodnot, fallback SET_MTA+UPLOAD u obou, hlášení zamčené ECU, master rámce Tx / slave Rx, DISCONNECT při Stop.

## Formáty trace (export a import)

- **Uložení:** menu CAN → Save Trace as … nebo tlačítko **Save…** nad tabulkou: Vector ASC (⌘S), Vector BLF, MF4 (ASAM MDF 4.1 bus logging, skupina `CAN_DataFrame`), PCAPNG (Wireshark, linktype SocketCAN 227, jedno rozhraní na kanál, Rx/Tx v `epb_flags`), PCAP (klasický, bez kanálu a směru), candump log.
- **Červené zprávy** (Tx na kanálu, který není připojený k HW, tedy neodeslané): PCAPNG je uloží s komentářem paketu „not sent: CHn was not connected to the hardware“ (Wireshark ho ukáže, BusTap je po načtení zase zobrazí červeně). ASC, BLF, MF4, PCAP a candump takové označení neumí, proto je vynechají; stavový řádek po uložení řekne kolik.
- **Načtení:** CAN → Open Trace… (⌥⌘O), jen když není připojeno. Formát se pozná z obsahu (ne z přípony). Směr, kanál a čas jdou ze souboru; Count a Δt se přepočítají. Max. `AppModel.capacity` rámců.
- BLF: objekty CAN_MESSAGE (1/86), CAN_ERROR_EXT (73), CAN_FD_MESSAGE (100/101), kontejnery zlib nebo nekomprimované; zápis zlib po 128 kB.
- MF4 import: DT / DZ (deflate i transpozice) / DL / HL, record ID, VLSD DataBytes (SD i VLSC), skupiny CAN_DataFrame a CAN_ErrorFrame; BusChannel 1 = CH1 (soubory z python-can s 0 se poznají). MF4 export neukládá error frames. Remote frames se při importu všech formátů přeskakují (BusTap je neumí zobrazit).
- Ověření nezávislou čtečkou: export BLF, ASC a MF4 čte python-can 4.6.1, MF4 i asammdf 8.8 (včetně příznaků bus logging a typu sběrnice); import souborů z python-can a asammdf (`samples/traces/`, i oba komprimované MF4). Jen proti vlastnímu zápisu: PCAP/PCAPNG (`tcpdump` na macOS přečte strukturu souboru, CAN pole ale nedekóduje) a ručně psané `canoe-style.asc`. Neověřeno: otevření v CANoe / CANalyzer / Wireshark, skutečné záznamy z Linuxu (`tcpdump -i any` dává linktype SLL, ten import odmítne). Kontroly bez UI: `BusTap --trace-tool sample|dump|convert|big …`.
- Nejistoty: čas v hlavičce BLF se bere jako UTC (podle python-can) – kdyby BLF z CANoe ukázal posun přesně o časové pásmo, je to tady; rozestupy rámců to neovlivní. ASC `timestamps relative` čtu jako rozdíl od předchozí události. ASC řádky `TxRq` se přeskakují.

## Výpis podle ID a Send now

- Nad tabulkou přepínač **Time | By ID**. By ID = jeden řádek na kanál + ID + Rx/Tx, který se přepisuje posledními daty; sloupec Time ukazuje Δt od předchozí zprávy se stejným ID, Count počet; nové ID přidá řádek (pořadí podle prvního výskytu). Filtr a hledání platí dál. Přepnutí zpět ukáže celou časovou řadu.
- V seznamu odesílaných zpráv má každý řádek tlačítko **Send now**: pošle jednu zprávu hned, i když řádek zrovna běží cyklicky (s E2E má jednorázové odeslání vlastní čítač).

## Ikona

- `Resources/AppIcon.icns` (a náhled `AppIcon-1024.png`) kreslí `swift tools/make-icon.swift` v barvách firmy: černá, bílá/šedá, červená #e63946. Motiv: rozdílový signál CAN_H / CAN_L a červená „sonda“ z červené linky (jako linka hlavičky webu). `build-app.sh` ji kopíruje do bundlu.

## DBC

- CAN → **DBC Files…** (⇧⌘D) nebo tlačítko **DBC…** nad tabulkou: načtení jednoho nebo víc `.dbc`, každý pro všechny kanály nebo jen pro jeden. Seznam se pamatuje.
- Tabulka: sloupec **Message** = jméno zprávy z DBC, v **Notes** hodnoty signálů (`Signal=hodnota jednotka`, texty z `VAL_`), po najetí myší na Message/Notes celý seznam signálů s odesílatelem a komentáři. Hledání najde i jméno zprávy.
- Umí: STD/EXT ID, Intel i Motorola, signed, float (SIG_VALTYPE_), faktor/offset, jednoduchý multiplex (`M` / `mN`), komentáře `CM_` (i víceřádkové), kódování UTF-8 i Windows-1252. Neumí: rozšířený multiplex (`SG_MUL_VAL_`), CAN FD délky přes 8 B v DBC atributech se neřeší (dekóduje se z dat, která přijdou).
- Ověřeno: vlastní testovací `samples/test.dbc` (unit testy) a reálný gateway K-Matrix s multiplexem (118 zpráv, 1117 signálů; není v repu).
