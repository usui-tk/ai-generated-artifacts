# ISO acquisition signature fixtures

The `media-fixture-signature-public.asc` OpenPGP public key and detached signatures test actual GnuPG verification without a private key or network at test time. The `.bin` extension preserves the vendor-checksum fixture bytes across Git checkouts. The `good` and `duplicate` checksum fixtures use CRLF. The `changed` input has a different signed digest and `duplicate` repeats the same filename. Synthetic media bytes live in `tests/media-test-production.bats`. Production verifies the vendor key and pinned metadata of the selected profile.

## Oracle Linux 10.3 x86_64

`media-fixture-oracle-10.3-checksum.asc` is the vendor clear-signed U3 checksum bundle from Oracle's checksum page, captured on 2026-12-07 JST. The web text transport normalized OpenPGP armor whitespace. The original signature verifies with the pinned Oracle Linux 10 ISO release key in the guest profile. The bundle covers the full DVD, RHCK Boot ISO, and UEK Boot ISO. The tests accept only the full DVD pin and exercise a changed signed message and a different profile pin. [Oracle signed checksum](https://linux.oracle.com/security/gpg/checksum/OracleLinux-R10-U3-Server-x86_64.checksum)
