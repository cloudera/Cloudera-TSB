# [TSB-1027] - Mitigation Advisory for (Java4Shell)

The files in this directory are related to **[TSB-1027] - Mitigation Advisory for (Java4Shell)** (`CVE-2026-114938`), specifically for **Cloudera Data Engineering (CDE) on Cloud** (Public Cloud and Private Cloud).

## Included Files

* `CDE/java-scan.sh` — Read-only script to inspect running containers for Java versions, CPU `avx512vbmi` support, and JVM Base64 intrinsic settings.
* `CDE/report-vulnerability-status.sh` — Script to scan CDE namespaces and generate a CSV summary of container mitigation status.

Refer to the official **TSB-1027** advisory on the Cloudera portal for complete details and mitigation instructions.
