# Security policy

## Reporting a vulnerability

Please report security problems privately. Do not open a public issue or pull request for them.

Use GitHub's private vulnerability reporting: open <https://github.com/hoejriis/mecon-app/security/advisories/new>, or the repository's **Security** tab and choose **Report a vulnerability**. Include what is affected (component and commit), how to reproduce it, and what an attacker could gain. A proof of concept helps, but please do not test against systems or devices you do not own.

You will get an acknowledgement on the report. The fix is discussed there, and once it is merged the advisory is published. Reporters are credited unless they ask not to be.

## Scope

In scope: the code in this repository. That covers the app, its services and widgets, the `MECONReaderAPI` package, and the CI workflows.

Out of scope:

- vulnerabilities in the upstream MeshCore One app or the MeshCore library that also exist upstream (please report those to the upstream project as well);
- vulnerabilities in third-party dependencies with no demonstrated impact on this project (please report those upstream);
- device firmware and the Backend, which have their own repositories;
- findings that need physical access to an unlocked device, or social engineering;
- denial of service by volume alone, including radio flooding.

## Supported versions

There is no App Store release; internal TestFlight builds exist. Fixes go into `main`.
