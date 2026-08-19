# Security policy

Please report vulnerabilities privately through GitHub Security Advisories.
Do not include credentials, private SSH keys, device addresses, or unredacted
runtime archives in an issue.

The most important safety properties are:

- never write to or replace SteamOS files under `/usr`;
- never evaluate state-file values as shell code;
- fail closed on modified plugin-owned files or malformed transaction state;
- preserve every stock profile observed before installation;
- restore the exact pre-transaction user files after an interrupted change;
- resolve bundled FFmpeg libraries only from the versioned plugin runtime;
- require a live ELD capability check before enabling DD+ 7.1.

Support is limited to the latest tagged release.
