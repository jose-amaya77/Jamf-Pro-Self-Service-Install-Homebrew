# Jamf-Pro-Self-Service-Install-Homebrew
Homebrew deployment via Jamf Pro Self-Service

The Bash script automates the installation of Homebrew via Jamf Pro Self Service on Apple Silicon Macs running macOS 15 or later. The script runs with root privileges, identifies the currently logged-in user, installs missing Xcode Command Line Tools, and executes the Homebrew installation in the context of the logged-in user.
