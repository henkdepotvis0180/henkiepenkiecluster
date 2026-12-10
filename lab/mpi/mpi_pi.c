#define _POSIX_C_SOURCE 200809L

#include <inttypes.h>
#include <errno.h>
#include <mpi.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static int parse_steps(int argc, char **argv, uint64_t *steps) {
    char *end = NULL;
    unsigned long long parsed;

    if (argc != 2 || argv[1][0] == '\0' || argv[1][0] == '-') {
        return 0;
    }
    errno = 0;
    parsed = strtoull(argv[1], &end, 10);
    if (errno == ERANGE || end == argv[1] || *end != '\0' || parsed == 0) {
        return 0;
    }
    *steps = (uint64_t)parsed;
    return 1;
}

int main(int argc, char **argv) {
    int rank = 0;
    int size = 0;
    char hostname[256] = "unknown";
    uint64_t steps = 0;
    uint64_t quotient;
    uint64_t remainder;
    uint64_t start;
    uint64_t count;
    uint64_t i;
    double local_sum = 0.0;
    double local_pi;
    double pi = 0.0;
    double started = 0.0;
    double elapsed = 0.0;

    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);

    if (!parse_steps(argc, argv, &steps)) {
        if (rank == 0) {
            fprintf(stderr, "Gebruik: mpi-pi POSITIEF_AANTAL_ITERATIES\n");
        }
        MPI_Abort(MPI_COMM_WORLD, 2);
        return 2;
    }

    (void)gethostname(hostname, sizeof(hostname) - 1);
    hostname[sizeof(hostname) - 1] = '\0';
    printf("MPI rank %d/%d op %s\n", rank, size, hostname);
    fflush(stdout);

    quotient = steps / (uint64_t)size;
    remainder = steps % (uint64_t)size;
    count = quotient + ((uint64_t)rank < remainder ? 1U : 0U);
    start = (uint64_t)rank * quotient + ((uint64_t)rank < remainder ? (uint64_t)rank : remainder);

    MPI_Barrier(MPI_COMM_WORLD);
    if (rank == 0) {
        started = MPI_Wtime();
    }

    for (i = start; i < start + count; ++i) {
        const double x = ((double)i + 0.5) / (double)steps;
        local_sum += 4.0 / (1.0 + x * x);
    }
    local_pi = local_sum / (double)steps;

    MPI_Reduce(&local_pi, &pi, 1, MPI_DOUBLE, MPI_SUM, 0, MPI_COMM_WORLD);
    if (rank == 0) {
        elapsed = MPI_Wtime() - started;
        printf("\nPI_RESULT=%.12f\n", pi);
        printf("ITERATIONS=%" PRIu64 " RANKS=%d ELAPSED_SECONDS=%.3f\n", steps, size, elapsed);
        fflush(stdout);
    }

    MPI_Finalize();
    return 0;
}
