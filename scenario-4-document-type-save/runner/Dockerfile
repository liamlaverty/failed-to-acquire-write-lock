# Playwright runner: Microsoft's Playwright image (Chromium and its dependencies included) plus the script.
FROM mcr.microsoft.com/playwright:v1.64.1-noble
WORKDIR /runner
COPY package.json ./
RUN npm install --omit=dev --no-audit --no-fund
COPY demo.js probes.js ./
USER pwuser
