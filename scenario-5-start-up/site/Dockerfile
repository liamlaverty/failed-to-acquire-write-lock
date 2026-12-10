# A default Umbraco site from the published packages, plus WriteLockLookKitDemo.cs (everything off unless enabled),
# with the Delivery API registered in Program.cs (.AddDeliveryApi()) for the public-read probe.
# The connection string and the unattended-install settings are passed at run time (docker-compose.yml).
# umbraco/Data is created here so that a named volume mounted on it is owned by the site user (it keeps the
# Examine indexes and other local state when the container is recreated).
FROM debian:bookworm-slim
ARG UMBRACO_VERSION=17.8.3
ARG DOTNET_CHANNEL=10.0
ARG BOGUS_VERSION=35.6.5
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl libicu72 \
 && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh \
 && bash /tmp/dotnet-install.sh --channel "${DOTNET_CHANNEL}" --install-dir /opt/dotnet && rm /tmp/dotnet-install.sh
ENV PATH="/opt/dotnet:${PATH}" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
RUN useradd --create-home --uid 10001 site
USER site
WORKDIR /home/site
COPY --chown=10001:10001 WriteLockLookKitDemo.cs /home/site/extra/WriteLockLookKitDemo.cs
RUN dotnet new install "Umbraco.Templates::${UMBRACO_VERSION}" \
 && dotnet new umbraco --name Demo --output /home/site/Demo --friendly-name "WriteLockLookKit Demo" \
      --development-mode BackofficeDevelopment --models-mode InMemoryAuto --telemetry-level Minimal \
 && cd /home/site/Demo \
 && cp /home/site/extra/WriteLockLookKitDemo.cs ./WriteLockLookKitDemo.cs \
 && sed -i 's/\.AddWebsite()/.AddWebsite()\n    .AddDeliveryApi()/' Program.cs && grep -q 'AddDeliveryApi()' Program.cs \
 && dotnet add package Bogus --version "${BOGUS_VERSION}" \
 && (grep -q 'Umbraco.Cms.DevelopmentMode.Backoffice' Demo.csproj || dotnet add package Umbraco.Cms.DevelopmentMode.Backoffice --version "${UMBRACO_VERSION}") \
 && dotnet publish -c Release -o /home/site/app \
 && rm -rf /home/site/Demo /home/site/.nuget/packages \
 && mkdir -p /home/site/app/umbraco/Data
WORKDIR /home/site/app
ENV ASPNETCORE_URLS=http://0.0.0.0:8080 ASPNETCORE_ENVIRONMENT=Production
EXPOSE 8080
CMD ["dotnet", "Demo.dll"]
