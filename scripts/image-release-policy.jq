if .SchemaVersion != 2 or .ArtifactType != "container_image" or .Metadata.ImageID != $id or
  .Metadata.ImageConfig.os != "linux" or .Metadata.ImageConfig.architecture != "amd64" or
  (.Results | type) != "array" or ([.Results[].Class] | index("os-pkgs")) == null
then error("Trivy did not report OS coverage for the expected Linux/amd64 image")
else [
  .Results[] | .Vulnerabilities[]? |
  select((.Severity == "HIGH" or .Severity == "CRITICAL") and ((.FixedVersion // "") != "")) |
  {id: .VulnerabilityID, severity: .Severity, package: .PkgName,
   installed: .InstalledVersion, fixed: .FixedVersion}
] end
