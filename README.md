# failed-to-acquire-write-lock
This repository aims to create a reliable reproduction of Umbraco's "failed to acquire write lock" issue

## What is this?

So, Umbraco has this really gnarly bug ["Failed to acquire write lock for id: -333"](https://github.com/umbraco/Umbraco-CMS/issues/14195), which opened in May 2023, and is still unresolved. The github isuse has 40+ participants and more than 100 comments. I've personally encountered this issue on lots of big Umbraco sites in the past. 

One of the main problems with the issue is that there's no reliable way to reproduce it, just lots and lots of people saying "my seup is X/Y/Z, and I encountered the issue". Because it's mostly noticed in production sites (or closed source ones), and because it only happens intermittently, nobody in the community has been able to donate a reliable reproduction of the bug.

This repository aims to provide a series of sample sites which reliably reproduce the error.

## AI Use

This report is human authored. Investigations and testing were conducted in collaboration with Anthropic's Claude series models. The Umbraco instances, Playwright scripts, and docker scripts were all produced by Claude.


## Why am I doing this?

Recently, I've been doing on a bunch of volunteer security auditing of the Umbraco repositories (you may have needed to upgrade your site as a result, sorry about that). The tooling I've built up is focussed on vulnerability discovery & proof of concept generation, but I thought I could adapt it a little, and aim it at this issue. I've re-used a lot of the findings in my security research to drill into this bug.


## What's in the repo?

A bunch of reproduction directories, each of which contains:

- A pair of docker containers networked togehter, including:
  - Base install of Umbraco-CMS's LTS version, with a bunch of Bogus generated content
  - A MSSQL server (optional if the proof of concept requires MSSQL)
- A set of Playwright scripts which reliably reproduce the error
- *Sometimes* a small bespoke plugin, which causes the error to happen more reliably than it would in production
