FROM mcr.microsoft.com/azurelinux/core@sha256:96b2ae09f11833557569faaa75d4b8690eaaa08bc003298046785683418a1085
LABEL org.opencontainers.image.title="ISO-to-AMI Azure Linux 4 tests"
ENTRYPOINT ["/bin/bash", "/project/tests/oci-run-case.sh"]
