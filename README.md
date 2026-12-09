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

Vul de SSH-doelen van de drie workers in wanneer het script daarom vraagt. De standaardnamen zijn `root@cluster002`, `root@cluster003` en `root@cluster004`. Als die namen niet via DNS werken, gebruik dan `root@<Tailscale-IP>`. Een niet-root SSH-account mag ook, mits het `tailscale ip -4` kan uitvoeren en `sudo` kan gebruiken. SSH-wachtwoorden worden niet opgeslagen.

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

## Nieuwe versie ophalen

Als je later de scripts uit GitHub wilt vernieuwen, voer dan op cluster001 uit:

```bash
cd /root/computecluster-tools
git pull --ff-only
```

Daarna kun je de bijgewerkte uitrolscripts gebruiken. De repository bevat scripts en voorbeeldconfiguraties; machineconfiguraties, Tailscale-adressen, wachtwoorden en modelbestanden horen op de machines zelf.
