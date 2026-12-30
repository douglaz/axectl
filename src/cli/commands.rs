use crate::api::{DeviceFilter, DeviceType};
use anyhow::Result;
use clap::{Parser, Subcommand, ValueEnum};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::str::FromStr;

#[derive(Parser)]
#[command(name = "axectl")]
#[command(about = "CLI tool for managing Bitaxe and NerdQAxe miners")]
#[command(version)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Commands,

    /// Output format (text or json)
    #[arg(long, value_enum, default_value = "text", global = true)]
    pub format: OutputFormat,

    /// Disable colored output
    #[arg(long, global = true)]
    pub no_color: bool,

    /// Enable debug logging
    #[arg(long, short, global = true)]
    pub verbose: bool,

    /// Cache directory for device data (defaults to ~/.cache/axectl/devices)
    #[arg(long, global = true)]
    pub cache_dir: Option<PathBuf>,
}

#[derive(Clone, Copy, ValueEnum, PartialEq)]
pub enum OutputFormat {
    Text,
    Json,
}

/// Wrapper type for device filtering in CLI that can parse both
/// specific device types (bitaxe-ultra, nerdqaxe-plus) and
/// group filters (bitaxe, nerdqaxe, all)
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct DeviceFilterArg(pub DeviceFilter);

impl FromStr for DeviceFilterArg {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        DeviceFilter::from_str(s).map(DeviceFilterArg)
    }
}

impl std::fmt::Display for DeviceFilterArg {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.0)
    }
}

#[derive(Subcommand)]
pub enum Commands {
    /// Discover miners on the network
    Discover {
        /// Specific network range to scan (auto-detected if not specified)
        #[arg(long)]
        network: Option<String>,

        /// Discovery timeout in seconds
        #[arg(long, default_value = "5")]
        timeout: u64,

        /// Disable mDNS discovery
        #[arg(long)]
        no_mdns: bool,
    },

    /// List known devices with statistics
    List {
        /// Include offline devices
        #[arg(long)]
        all: bool,

        /// Skip fetching live statistics (faster)
        #[arg(long)]
        no_stats: bool,

        /// Enable continuous monitoring
        #[arg(long, short)]
        watch: bool,

        /// Update interval in seconds (with --watch)
        #[arg(long, default_value = "30", value_parser = clap::value_parser!(u64).range(1..))]
        interval: u64,

        /// Perform network discovery before listing
        #[arg(long)]
        discover: bool,

        /// Network range to scan (auto-detected if not specified, only with --discover)
        #[arg(long)]
        network: Option<String>,

        /// Discovery timeout in seconds (only with --discover)
        #[arg(long, default_value = "30")]
        timeout: u64,

        /// Skip mDNS discovery (only with --discover)
        #[arg(long)]
        no_mdns: bool,

        /// Filter devices by type (e.g., bitaxe-ultra, bitaxe-max, nerdqaxe, bitaxe, all)
        #[arg(long, value_name = "TYPE")]
        device_type: Option<DeviceFilterArg>,

        /// Alert on high temperature (celsius, only with --watch)
        #[arg(long, value_parser = parse_positive_finite)]
        temp_alert: Option<f64>,

        /// Alert on hashrate drop (percentage, only with --watch)
        #[arg(long, value_parser = parse_positive_finite)]
        hashrate_alert: Option<f64>,

        /// Show per-type summaries
        #[arg(long)]
        type_summary: bool,
    },

    /// Control a device
    Control {
        /// Device name or IP
        device: String,

        /// Action to perform
        #[command(subcommand)]
        action: ControlAction,
    },

    /// Monitor devices continuously
    Monitor {
        /// Update interval in seconds
        #[arg(long, default_value = "1", value_parser = clap::value_parser!(u64).range(1..))]
        interval: u64,

        /// Alert on high temperature (celsius)
        #[arg(long, value_parser = parse_positive_finite)]
        temp_alert: Option<f64>,

        /// Alert on low hashrate (percentage drop)
        #[arg(long, value_parser = parse_positive_finite)]
        hashrate_alert: Option<f64>,

        /// Monitor only devices of a specific type
        #[arg(long, value_name = "TYPE")]
        device_type: Option<DeviceFilterArg>,

        /// Show per-type summaries
        #[arg(long)]
        type_summary: bool,

        /// Include offline devices
        #[arg(long)]
        all: bool,

        /// Skip fetching live statistics (faster)
        #[arg(long)]
        no_stats: bool,

        /// Enable background network discovery
        #[arg(long)]
        discover: bool,

        /// Discovery interval in seconds (with --discover)
        #[arg(long, default_value = "60", value_parser = clap::value_parser!(u64).range(1..))]
        discover_interval: u64,

        /// Network range to scan (auto-detected if not specified, only with --discover)
        #[arg(long)]
        network: Option<String>,

        /// Skip mDNS discovery (only with --discover)
        #[arg(long)]
        no_mdns: bool,
    },

    /// Bulk operations on groups of devices
    Bulk {
        #[command(subcommand)]
        action: BulkAction,
    },

    /// Start MCP (Model Context Protocol) server for AI assistant integration
    #[cfg(feature = "mcp")]
    McpServer,
}

#[derive(Subcommand)]
pub enum ControlAction {
    /// Switch to manual fan control at a percentage (20-100), checked by reading it back
    SetFanSpeed {
        speed: u8,
        /// Restart the device after it applies the change
        #[arg(long)]
        restart: bool,
    },

    /// Restart the device
    Restart,

    /// Update system settings, then read them back to check the device applied them
    UpdateSettings {
        /// JSON object using the firmware's setting names, e.g.
        /// '{"stratumURL": "pool.example.com", "stratumPort": 3333, "stratumUser": "bc1q....worker"}'
        /// or '{"frequency": 525, "coreVoltage": 1150}'
        settings: String,
        /// Restart the device after it applies the change (pool, WiFi and hostname
        /// settings take effect only after a restart on most firmware)
        #[arg(long)]
        restart: bool,
    },

    /// Scan for WiFi networks
    WifiScan,

    /// Update firmware (not supported yet: refused, nothing is sent)
    UpdateFirmware {
        /// Firmware URL or file path
        firmware: String,
    },

    /// Update AxeOS web interface (not supported yet: refused, nothing is sent)
    UpdateAxeOs {
        /// AxeOS update URL or file path
        axeos: String,
    },

    /// Show current device configuration
    ShowConfig,
}

#[derive(Subcommand)]
pub enum BulkAction {
    /// Restart selected devices
    Restart {
        /// Filter by device type (can be specified multiple times)
        #[arg(long = "device-type", value_name = "TYPE")]
        device_types: Vec<DeviceType>,
        /// Target specific IP addresses (can be specified multiple times)
        #[arg(long = "ip-address", value_name = "IP")]
        ip_addresses: Vec<String>,
        /// Target all devices
        #[arg(long, conflicts_with_all = ["device_types", "ip_addresses"])]
        all: bool,
        /// Skip confirmation prompt (required with --format json)
        #[arg(long)]
        force: bool,
    },

    /// Switch selected devices to manual fan control at a percentage, checked by reading it back
    SetFanSpeed {
        /// Fan speed percentage (20-100)
        speed: u8,
        /// Filter by device type (can be specified multiple times)
        #[arg(long = "device-type", value_name = "TYPE")]
        device_types: Vec<DeviceType>,
        /// Target specific IP addresses (can be specified multiple times)
        #[arg(long = "ip-address", value_name = "IP")]
        ip_addresses: Vec<String>,
        /// Target all devices
        #[arg(long, conflicts_with_all = ["device_types", "ip_addresses"])]
        all: bool,
        /// Skip confirmation prompt (required with --format json)
        #[arg(long)]
        force: bool,
        /// Restart the devices that applied the change
        #[arg(long)]
        restart: bool,
    },

    /// Update settings for selected devices, then read them back to check each device applied them
    UpdateSettings {
        /// JSON object using the firmware's setting names, e.g.
        /// '{"stratumURL": "pool.example.com", "stratumPort": 3333}' or '{"frequency": 525}'
        settings: String,
        /// Filter by device type (can be specified multiple times)
        #[arg(long = "device-type", value_name = "TYPE")]
        device_types: Vec<DeviceType>,
        /// Target specific IP addresses (can be specified multiple times)
        #[arg(long = "ip-address", value_name = "IP")]
        ip_addresses: Vec<String>,
        /// Target all devices
        #[arg(long, conflicts_with_all = ["device_types", "ip_addresses"])]
        all: bool,
        /// Skip confirmation prompt (required with --format json)
        #[arg(long)]
        force: bool,
        /// Restart the devices that applied the change (pool, WiFi and hostname settings
        /// take effect only after a restart on most firmware)
        #[arg(long)]
        restart: bool,
    },

    /// Scan WiFi on selected devices
    WifiScan {
        /// Filter by device type (can be specified multiple times)
        #[arg(long = "device-type", value_name = "TYPE")]
        device_types: Vec<DeviceType>,
        /// Target specific IP addresses (can be specified multiple times)
        #[arg(long = "ip-address", value_name = "IP")]
        ip_addresses: Vec<String>,
        /// Target all devices
        #[arg(long, conflicts_with_all = ["device_types", "ip_addresses"])]
        all: bool,
    },

    /// Update firmware on selected devices (not supported yet: refused, nothing is sent)
    UpdateFirmware {
        /// Firmware URL or file path
        firmware: String,
        /// Filter by device type (can be specified multiple times)
        #[arg(long = "device-type", value_name = "TYPE")]
        device_types: Vec<DeviceType>,
        /// Target specific IP addresses (can be specified multiple times)
        #[arg(long = "ip-address", value_name = "IP")]
        ip_addresses: Vec<String>,
        /// Target all devices
        #[arg(long, conflicts_with_all = ["device_types", "ip_addresses"])]
        all: bool,
        /// Skip confirmation prompt (required with --format json)
        #[arg(long)]
        force: bool,
        /// Maximum parallel operations
        #[arg(long, default_value = "5", value_parser = clap::builder::RangedU64ValueParser::<usize>::new().range(1..))]
        parallel: usize,
    },

    /// Update AxeOS on selected devices (not supported yet: refused, nothing is sent)
    UpdateAxeOs {
        /// AxeOS update URL or file path
        axeos: String,
        /// Filter by device type (can be specified multiple times)
        #[arg(long = "device-type", value_name = "TYPE")]
        device_types: Vec<DeviceType>,
        /// Target specific IP addresses (can be specified multiple times)
        #[arg(long = "ip-address", value_name = "IP")]
        ip_addresses: Vec<String>,
        /// Target all devices
        #[arg(long, conflicts_with_all = ["device_types", "ip_addresses"])]
        all: bool,
        /// Skip confirmation prompt (required with --format json)
        #[arg(long)]
        force: bool,
        /// Maximum parallel operations
        #[arg(long, default_value = "5", value_parser = clap::builder::RangedU64ValueParser::<usize>::new().range(1..))]
        parallel: usize,
    },

    /// Show configuration for selected devices
    ShowConfig {
        /// Filter by device type (can be specified multiple times)
        #[arg(long = "device-type", value_name = "TYPE")]
        device_types: Vec<DeviceType>,
        /// Target specific IP addresses (can be specified multiple times)
        #[arg(long = "ip-address", value_name = "IP")]
        ip_addresses: Vec<String>,
        /// Target all devices
        #[arg(long, conflicts_with_all = ["device_types", "ip_addresses"])]
        all: bool,
    },

    /// Update bitcoin address for selected devices (automatically appends hostname)
    UpdateBitcoinAddress {
        /// Bitcoin address to set (hostname will be appended automatically)
        bitcoin_address: String,
        /// Filter by device type (can be specified multiple times)
        #[arg(long = "device-type", value_name = "TYPE")]
        device_types: Vec<DeviceType>,
        /// Target specific IP addresses (can be specified multiple times)
        #[arg(long = "ip-address", value_name = "IP")]
        ip_addresses: Vec<String>,
        /// Target all devices
        #[arg(long, conflicts_with_all = ["device_types", "ip_addresses"])]
        all: bool,
        /// Skip confirmation prompt (required with --format json)
        #[arg(long)]
        force: bool,
        /// Restart the devices that applied the change (on most firmware the pool user
        /// takes effect only after a restart)
        #[arg(long)]
        restart: bool,
    },
}

impl Cli {
    pub async fn run(self) -> Result<()> {
        // Initialize logging
        if self.verbose {
            // Configure tracing to output to stderr instead of stdout
            tracing_subscriber::fmt()
                .with_writer(std::io::stderr)
                .init();
        }

        match self.command {
            Commands::Discover {
                network,
                timeout,
                no_mdns,
            } => {
                handlers::discover(
                    network,
                    timeout,
                    !no_mdns,
                    self.format,
                    !self.no_color,
                    self.cache_dir.as_deref(),
                )
                .await
            }
            Commands::List {
                all,
                no_stats,
                watch,
                interval,
                discover,
                network,
                timeout,
                no_mdns,
                device_type,
                temp_alert,
                hashrate_alert,
                type_summary,
            } => {
                let args = handlers::ListArgs {
                    all,
                    no_stats,
                    watch,
                    interval,
                    discover,
                    network,
                    timeout,
                    no_mdns,
                    device_type,
                    temp_alert,
                    hashrate_alert,
                    type_summary,
                    format: self.format,
                    color: !self.no_color,
                    cache_dir: self.cache_dir.as_deref(),
                };
                handlers::list(args).await
            }
            Commands::Control { device, action } => {
                handlers::control(
                    device,
                    action,
                    self.format,
                    !self.no_color,
                    self.cache_dir.as_deref(),
                )
                .await
            }
            Commands::Monitor {
                interval,
                temp_alert,
                hashrate_alert,
                device_type,
                type_summary,
                all,
                no_stats,
                discover,
                discover_interval,
                network,
                no_mdns,
            } => {
                handlers::monitor_async(handlers::monitor_async::AsyncMonitorConfig {
                    interval,
                    temp_alert,
                    hashrate_alert,
                    type_filter: device_type,
                    type_summary,
                    format: self.format,
                    color: !self.no_color,
                    cache_dir: self.cache_dir.as_deref(),
                    all,
                    no_stats,
                    discover,
                    discover_interval,
                    network,
                    no_mdns,
                })
                .await
            }
            Commands::Bulk { action } => {
                handlers::bulk(
                    action,
                    self.format,
                    !self.no_color,
                    self.cache_dir.as_deref(),
                )
                .await
            }
            #[cfg(feature = "mcp")]
            Commands::McpServer => {
                use crate::mcp_server::{McpServerConfig, start_mcp_server};

                let config = McpServerConfig {
                    cache_dir: self.cache_dir,
                };

                start_mcp_server(config).await
            }
        }
    }
}

pub mod handlers;

fn parse_positive_finite(s: &str) -> Result<f64, String> {
    let v: f64 = s
        .parse()
        .map_err(|_| format!("'{s}' is not a valid number"))?;
    if !v.is_finite() || v <= 0.0 {
        return Err(format!("must be a finite number greater than 0, got '{s}'"));
    }
    Ok(v)
}
