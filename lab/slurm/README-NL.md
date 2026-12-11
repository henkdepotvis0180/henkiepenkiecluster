# Slurm-rekenplanner

Slurm voegt een queue en CPU-/geheugenreserveringen toe aan de bestaande Debian 13/Tailscale-cluster. MPI-programma's kunnen daardoor onder Slurm op meerdere machines draaien. Slurm maakt een gewone applicatie niet vanzelf multi-node; de applicatie moet zelf parallel werk ondersteunen.

## Voorwaarden

- ComputeCluster is gezond: `clusterctl check` slaagt op cluster001.
- De MPI-setup is al gedaan: `bash lab/mpi/setup.sh` heeft `cluster-mpi-test` en de MPI-pi-binary op alle machines geplaatst.
- De machines gebruiken Debian 13 amd64, Tailscale op `tailscale0`, en hebben internet voor Debian-pakketten.
- Root op cluster001 kan met de bestaande `ccmpi-ID`-SSH-aliases naar alle workers.

## Installeren op cluster001

Voer dit uit in een root-shell op cluster001:

```bash
cd /root/computecluster-tools
git pull --ff-only
bash lab/slurm/setup.sh
```

Controleer de node- en geheugengegevens en typ `START`. De uitrol installeert Slurm, MUNGE en Open MPI vanaf Debian, maakt een `clusterjob`-account met dezelfde UID/GID op elke actieve node, controleert dat de Slurm- en MUNGE-serviceaccounts dezelfde UID/GID hebben, deelt een MUNGE-sleutel via de bestaande SSH/Tailscale-verbinding en configureert `srun` via PMIx. Het jobaccount heeft geen inlogwachtwoord; root kan ermee werken via `su - clusterjob` of `runuser`.

Voor elke worker kan het script om het rootwachtwoord vragen via `su` als `sudo` ontbreekt. Wachtwoorden worden niet opgeslagen. De MUNGE-sleutel blijft buiten GitHub. Het script past geen NIC-, Tailscale-ACL- of firewallregels aan en laat de bestaande Llama-services staan.

Tijdens setup draait automatisch een korte `hostname`-opdracht via Slurm op alle actieve nodes. Daarna zijn deze beheeropdrachten beschikbaar:

```bash
sinfo -N -l       # node-status en CPU-aantallen
squeue -l         # wachtende en draaiende jobs
scontrol ping     # controllerverbinding
```

Een gewone Slurm-taak kun je vanuit de root-shell als jobaccount starten:

```bash
su - clusterjob
srun --partition=compute --mpi=none --nodes=4 --ntasks=4 --ntasks-per-node=1 hostname
```

Vervang `4` door het aantal actieve nodes als je cluster groter is.

## Bestaande MPI-pi-test via Slurm

Terwijl de drie Llama-workers draaien kun je de test laten lopen, maar ze kunnen de CPU-belasting beïnvloeden. Voor een zuivere meting kun je de Llama-workers tijdelijk stoppen vanuit de root-shell op cluster001. Met de bestaande SSH-aliases vraagt elke worker om het rootwachtwoord:

```bash
for id in $(awk -F '\t' '$4 == "active" && $1 + 0 > 1 {print $1}' /etc/computecluster/active.tsv); do
  ssh -tt "ccmpi-$id" 'su -c "systemctl stop computecluster-worker.service" root'
done
```

Start ze na de test weer:

```bash
for id in $(awk -F '\t' '$4 == "active" && $1 + 0 > 1 {print $1}' /etc/computecluster/active.tsv); do
  ssh -tt "ccmpi-$id" 'su -c "systemctl start computecluster-worker.service" root'
done
```

Een stopgezette Llama-worker is tijdelijk niet gezond voor `clusterctl check`; dat is verwacht. Controleer na het herstarten:

```bash
clusterctl check
```

Voer daarna de test uit als root op cluster001:

```bash
cluster-slurm-mpi-test
cluster-slurm-mpi-test --all-cores --steps 1000000000
cluster-slurm-mpi-test --ranks-per-node 2 --steps 500000000
```

De eerste opdracht gebruikt één rank per node. `--all-cores` gebruikt één rank per Slurm-CPU-thread en verdeelt de ranks volgens de CPU-aantallen per node. De uitvoer toont de MPI-ranks per hostname, `PI_RESULT`, het aantal iteraties, het aantal ranks en de rekentijd. Slurm start dit programma als `clusterjob`, nooit als root.

De MPI-communicatie van deze Slurm-test is expliciet aan `tailscale0` gebonden.

## Extra machines koppelen

Voeg de worker eerst toe aan ComputeCluster en controleer de Llama-health. Werk daarna de MPI-SSH-alias en Slurm-node-inventaris bij:

```bash
cd /root/computecluster-tools
bash lab/mpi/setup.sh
bash lab/slurm/setup.sh
```

Typ opnieuw `START`. Slurm hergebruikt de bestaande `clusterjob`-UID/GID en MUNGE-sleutel en neemt alle actieve nodes uit `active.tsv` op. De setup weigert de configuratie te wijzigen zolang er Slurm-jobs in de queue staan.

## Problemen oplossen

- `sinfo -N -l` toont `down` of `drain`: controleer op de betreffende machine `systemctl --no-pager --full status munge slurmd` en bekijk `journalctl -u munge -u slurmd -n 50 --no-pager`.
- De controller is niet bereikbaar: controleer `systemctl --no-pager --full status slurmctld` op cluster001 en of Tailscale tussen de nodes verkeer op TCP 6817/6818 toelaat. Als er daarnaast een firewall actief is, moeten deze poorten tussen de cluster-Tailscale-IP's openstaan.
- `srun`/PMIx mislukt: controleer met `srun --mpi=list` of `pmix` of `pmix_v5` staat vermeld en of Open MPI op alle machines staat.
- Een aanvullende firewall zoals UFW kan Slurm-verkeer blokkeren; deze installer verandert de firewall niet.


