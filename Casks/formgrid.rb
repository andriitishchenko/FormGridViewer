cask "formgrid" do
  version "0.1.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/andriitishchenko/FormGridViewer/releases/download/v#{version}/FormGrid-#{version}.pkg"
  name "FormGrid"
  desc "Delayed multi-camera replay and technique analysis for any sport"
  homepage "https://andriitishchenko.github.io/FormGridViewer/"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: :sonoma

  pkg "FormGrid-#{version}.pkg"

  uninstall quit:    "at.formgrid.macos",
            pkgutil: "at.formgrid.macos.pkg"

  zap trash: [
    "~/Library/Application Support/FormGridViewer",
    "~/Library/Preferences/at.formgrid.macos.plist",
  ]
end
