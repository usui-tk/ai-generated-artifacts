FROM public.ecr.aws/amazonlinux/amazonlinux@sha256:8fc67cade8ce6958c944f6e6883efc4122a95ee0094c30ff925ac9621c0fcabb
LABEL org.opencontainers.image.title="ISO-to-AMI Amazon Linux 2023 tests"
ENTRYPOINT ["/bin/bash", "/project/tests/oci-run-case.sh"]
