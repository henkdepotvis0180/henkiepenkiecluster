# ComputeCluster

ComputeCluster verdeelt één taalmodel over meerdere Debian-machines met CPU's die AVX2 ondersteunen. De automatische uitrol gebruikt het bestaande Tailscale-netwerk voor clusterverkeer. NIC 2 wordt door deze uitrol niet aangepast.

## Voorwaarden

- Debian 13 amd64 op alle machines.
- Tailscale is op alle machines geïnstalleerd en aangemeld bij hetzelfde tailnet.
- Op cluster001 werkt `tailscale ip -4` en kan SSH/SCP vanaf cluster001 de workers bereiken.
- De machines hebben internettoegang nodig om pakketten en Distributed Llama te installeren; cluster001 downloadt het model.

## Eerste cluster van vier machines

Voer dit uit in een root-shell via SSH op **cluster001**. Dit haalt de tools uit deze publieke repository en start de interactieve installatie:

```bash
apt update
apt install -y git
git clone --depth 1 https://github.com/henkdepotvis0180/henkiepenkiecluster.git /root/computecluster-tools
cd /root/computecluster-tools
bash deploy-from-root.sh initial4
```

Het script maakt de SSH-doelen automatisch aan volgens het patroon `clusterNNN@clusterNNN`, bijvoorbeeld `cluster002@cluster002`. Druk op Enter om die standaard te gebruiken. Als de machinenaam niet via DNS werkt, gebruik dan `cluster002@<Tailscale-IP>`. Je kunt de SSH-doelen aanpassen als de gebruikersnaam of hostnaam afwijkt. De gebruiker moet `sudo` kunnen gebruiken, of op de worker moet `su` beschikbaar zijn zodat je daar het rootwachtwoord kunt invoeren. Vul SSH-, sudo- en eventuele rootwachtwoorden zelf in; ze worden niet opgeslagen.

Controleer de getoonde hostnamen en Tailscale-adressen. Typ pas `START` als de lijst klopt. Het script installeert cluster001, kopieert de benodigde tools via SSH naar de workers en installeert die daar.

## Van vier naar acht machines

Zorg eerst dat de bestaande vier-machinecluster gezond is. Voer daarna op cluster001 uit:

```bash
cd /root/computecluster-tools
bash deploy-from-root.sh add4
```

Dit verwacht actieve node-IDs 1 t/m 4 en voegt workers 5 t/m 8 toe. Het controleert de clusterstatus en vraagt opnieuw om `START` voordat het wijzigingen uitvoert.

## Gebruik

Voer deze opdrachten op cluster001 uit:

```bash
clusterctl check
clusterctl chat
```

Of stuur één prompt:

```bash
clusterctl infer --prompt "Leg kort uit wat een CPU-cluster doet." --steps 32
```

De huidige Distributed Llama-configuratie verdeelt één model over maximaal acht machines. Zestien machines worden met deze runtime en modelconfiguratie niet ondersteund.

## SSH-sleutels en MPI-rekentest

Voor een losse rekentest die berekeningen over de actieve machines verdeelt, voer je op cluster001 uit:

```bash
cd /root/computecluster-tools
git pull --ff-only
bash lab/mpi/setup.sh
```

Typ `START` na controle van de node-lijst. Het script maakt een aparte SSH-sleutel op cluster001, installeert de publieke sleutel op workers en installeert Open MPI. Je voert SSH- en eventuele rootwachtwoorden zelf in; ze worden niet opgeslagen. De private SSH-sleutel wordt niet naar workers gekopieerd. De standaardrekentest gebruikt één proces per actieve machine en rapporteert de berekende pi-waarde en de hostname van iedere rank:

```bash
cluster-mpi-test
cluster-mpi-test --all-cores --steps 1000000000
```

De tweede opdracht gebruikt alle gedetecteerde logische CPU-threads en kan de actieve Distributed Llama-workers vertragen. Na het toevoegen van een worker aan de actieve ComputeCluster-inventaris voer je `bash lab/mpi/setup.sh` opnieuw uit om de MPI-hostlijst bij te werken. Zie [lab/mpi/README-NL.md](lab/mpi/README-NL.md) voor details.

## Nieuwe versie ophalen

Als je later de scripts uit GitHub wilt vernieuwen, voer dan op cluster001 uit:

```bash
cd /root/computecluster-tools
git pull --ff-only
```

Daarna kun je de bijgewerkte uitrolscripts gebruiken. De repository bevat scripts en voorbeeldconfiguraties; machineconfiguraties, Tailscale-adressen, wachtwoorden en modelbestanden horen op de machines zelf.

## Slurm-taakplanner

Slurm voegt een wachtrij en CPU-/geheugenreserveringen toe voor de actieve Debian/Tailscale-nodes. Parallelle programma's zoals MPI moeten zelf de samenwerking tussen machines verzorgen. Voer na de bestaande MPI-setup `bash lab/slurm/setup.sh` uit als root op `cluster001`. Zie [lab/slurm/README-NL.md](lab/slurm/README-NL.md) voor installatie, de MPI-rekentest via Slurm en het modulair toevoegen van workers.

