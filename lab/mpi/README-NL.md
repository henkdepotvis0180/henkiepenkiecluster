# SSH-sleutels en MPI-rekentest

Dit onderdeel voegt een aparte MPI-rekentest toe aan de bestaande Debian/Tailscale-cluster. Het wijzigt de Distributed Llama-service en de bestaande firewallconfiguratie niet.

## Installeren op cluster001

Start een root-shell op cluster001. Werk de checkout bij en start de inrichting:

```bash
cd /root/computecluster-tools
git pull --ff-only
bash lab/mpi/setup.sh
```

Controleer de node-lijst en typ `START`. Voor iedere worker die nog geen sleutel heeft, vraagt `ssh-copy-id` om het normale SSH-wachtwoord. Bij een worker zonder `sudo` vraagt `su` daarna om het rootwachtwoord voor de Open MPI-pakketten. De wachtwoorden worden niet opgeslagen.

Het script maakt op cluster001 een aparte Ed25519-sleutel zonder wachtwoordzin voor automatisch starten. De privésleutel blijft in `/root/.ssh`; alleen de publieke sleutel wordt aan de gewone login van iedere worker toegevoegd. De gebruikersnaam is standaard `clusterNNN`, bijvoorbeeld `cluster002` op node 2. Het script onthoudt de gekozen gebruikersnaam per actieve node en vraagt bij een nieuwe node alleen de ontbrekende login.

Het script installeert Open MPI op de actieve machines, maakt een hostbestand van de actieve inventaris en start direct de eerste rekentest. De MPI-data en PRRTE-besturing gebruiken `tailscale0`. De standaardtest gebruikt één proces per machine.

## Zelf testen

```bash
clusterctl check
cluster-mpi-test
```

Verwachte uitvoer bevat een `MPI rank ... op ...`-regel voor iedere actieve machine, gevolgd door bijvoorbeeld:

```text
PI_RESULT=3.141592653590
ITERATIONS=100000000 RANKS=4 ELAPSED_SECONDS=...
```

Voor een langere meting met één proces per machine:

```bash
cluster-mpi-test --steps 1000000000
```

Voor een test met alle gedetecteerde logische CPU-threads van alle machines:

```bash
cluster-mpi-test --all-cores --steps 1000000000
```

`--all-cores` bindt iedere MPI-rank aan een hardwarethread. Dat voorkomt dat een machine met SMT/Hyper-Threading meer ranks per fysieke core krijgt dan verwacht. De test kan de actieve Distributed Llama-workers merkbaar vertragen. Voor een kleiner aantal processen per machine kan bijvoorbeeld `cluster-mpi-test --ranks-per-node 2 --steps 500000000` worden gebruikt.

Een MPI-run wordt na 10 minuten automatisch gestopt. Voor langere berekeningen kan de limiet tijdelijk worden verhoogd, bijvoorbeeld met `COMPUTECLUSTER_MPI_TIMEOUT=1800 cluster-mpi-test --steps 5000000000`.

## Workers toevoegen

Voeg de worker eerst op de gebruikelijke manier toe aan ComputeCluster en zorg dat `clusterctl check` slaagt. Werk daarna vanuit de root-shell op cluster001 de MPI-hostlijst bij:

```bash
cd /root/computecluster-tools
git pull --ff-only
bash lab/mpi/setup.sh
```

De bestaande SSH-sleutels en gebruikerskeuzes blijven behouden. Het script installeert alleen ontbrekende pakketten en vraagt credentials interactief waar nodig. De hostlijst krijgt de nieuwe worker pas nadat deze in `active.tsv` actief is.

## Netwerkgedrag

De MPI-launcher gebruikt SSH alleen vanaf cluster001. Tree launching staat uit, zodat workers elkaars private SSH-sleutels niet nodig hebben. MPI-data loopt over IPv4 op de bestaande Tailscale-interface; dit verandert de IPv6-configuratie van Debian of Tailscale zelf niet. De setup verandert geen firewallregels. Een afzonderlijke UFW- of netwerkfirewall die verkeer tussen Tailscale-nodes blokkeert kan MPI-verkeer nog tegenhouden.
