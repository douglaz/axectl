use anyhow::{Result, bail};
use rmcp::{
    ErrorData as McpError, RoleServer,
    handler::server::ServerHandler,
    model::{
        CallToolRequestParams, CallToolResponse, CallToolResult, ContentBlock, ListToolsResult,
        PaginatedRequestParams, ServerCapabilities, ServerConfig, Tool,
    },
    schemars,
    service::{RequestContext, ServiceExt},
    tool,
    transport::stdio,
};
use serde::Deserialize;
use std::sync::Arc;
use tracing::info;

use crate::api::address::ensure_payout_address;
use crate::api::client::AxeOsClient;
use crate::api::models::{Device, DeviceFilter};
use crate::api::settings::SettingsUpdate;
use crate::cache::{DeviceCache, get_cache_dir};

/// Configuration for the MCP server
#[derive(Debug, Clone, Default)]
pub struct McpServerConfig {
    pub cache_dir: Option<std::path::PathBuf>,
}

/// The main MCP server for axectl
#[derive(Clone)]
pub struct AxectlMcpServer {
    config: McpServerConfig,
}

// Request structures for tools
#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct DiscoverDevicesRequest {
    #[schemars(description = "Network range to scan (auto-detected if not specified)")]
    pub network: Option<String>,
    #[schemars(description = "Discovery timeout in seconds")]
    pub timeout: Option<u64>,
    #[schemars(description = "Enable mDNS discovery")]
    pub use_mdns: Option<bool>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct ListDevicesRequest {
    #[schemars(description = "Include offline devices")]
    pub all: Option<bool>,
    #[schemars(description = "Skip fetching live statistics")]
    pub no_stats: Option<bool>,
    #[schemars(description = "Filter by device type (e.g., bitaxe-gamma, nerdqaxe-plus)")]
    pub device_type: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct GetDeviceStatsRequest {
    #[schemars(description = "Device name or IP address")]
    pub device: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct GetDeviceConfigRequest {
    #[schemars(description = "Device name or IP address")]
    pub device: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct SetFanSpeedRequest {
    #[schemars(description = "Device name or IP address")]
    pub device: String,
    #[schemars(description = "Fan speed percentage (0-100)")]
    pub speed: u8,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct RestartDeviceRequest {
    #[schemars(description = "Device name or IP address")]
    pub device: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct UpdateSettingsRequest {
    #[schemars(description = "Device name or IP address")]
    pub device: String,
    #[schemars(
        description = "Settings as a JSON object using the firmware's setting names, e.g. stratumURL, stratumPort, stratumUser, frequency, coreVoltage"
    )]
    pub settings: serde_json::Value,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct WifiScanRequest {
    #[schemars(description = "Device name or IP address")]
    pub device: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct BulkRestartRequest {
    #[schemars(description = "Device type filter (e.g., bitaxe-gamma)")]
    pub device_type: Option<String>,
    #[schemars(description = "List of IP addresses")]
    pub ip_addresses: Option<Vec<String>>,
    #[schemars(description = "Target all devices")]
    pub all: Option<bool>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct BulkSetFanSpeedRequest {
    #[schemars(description = "Fan speed percentage (0-100)")]
    pub speed: u8,
    #[schemars(description = "Device type filter")]
    pub device_type: Option<String>,
    #[schemars(description = "List of IP addresses")]
    pub ip_addresses: Option<Vec<String>>,
    #[schemars(description = "Target all devices")]
    pub all: Option<bool>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct BulkUpdateBitcoinAddressRequest {
    #[schemars(description = "Bitcoin address (hostname will be appended automatically)")]
    pub bitcoin_address: String,
    #[schemars(description = "Device type filter")]
    pub device_type: Option<String>,
    #[schemars(description = "List of IP addresses")]
    pub ip_addresses: Option<Vec<String>>,
    #[schemars(description = "Target all devices")]
    pub all: Option<bool>,
}

/// Start the MCP server
pub async fn start_mcp_server(config: McpServerConfig) -> Result<()> {
    let server = AxectlMcpServer::new(config);
    server.run().await
}

impl AxectlMcpServer {
    pub fn new(config: McpServerConfig) -> Self {
        Self { config }
    }

    /// Start the MCP server
    pub async fn run(self) -> Result<()> {
        // Initialize tracing only if not in test mode
        let log_level = std::env::var("RUST_LOG").unwrap_or_else(|_| "info".to_string());
        if log_level != "error" {
            info!("Starting axectl MCP server with stdio transport");
        }

        let service = self.serve(stdio()).await?;
        service.waiting().await?;

        Ok(())
    }

    // Helper method to get device from cache
    #[allow(dead_code)] // Actually used by multiple tool implementations but compiler doesn't detect it
    async fn get_device_from_cache(&self, device_id: &str) -> Result<crate::api::models::Device> {
        let cache_dir = get_cache_dir(self.config.cache_dir.as_deref())?;
        let cache = DeviceCache::load(cache_dir.as_ref()).unwrap_or_default();

        cache
            .find_device(device_id)
            .ok_or_else(|| anyhow::anyhow!("Device not found: {}", device_id))
    }

    /// Devices a bulk tool goes to, and an error result for each requested address that is
    /// not one of them. An unknown device type or no selector at all is an error, so neither
    /// can widen the selection to the whole fleet.
    fn bulk_targets(
        &self,
        device_type: Option<&str>,
        ip_addresses: Option<&[String]>,
        all: Option<bool>,
    ) -> Result<(Vec<Device>, Vec<serde_json::Value>)> {
        if !all.unwrap_or(false) && device_type.is_none() && ip_addresses.is_none() {
            bail!("Must specify all, device_type or ip_addresses");
        }
        let filter = device_type
            .map_or(Ok(DeviceFilter::All), DeviceFilter::from_str)
            .map_err(anyhow::Error::msg)?;

        let cache_dir = get_cache_dir(self.config.cache_dir.as_deref())?;
        let mut devices = DeviceCache::load(cache_dir.as_ref())?.get_devices_by_filter(filter);
        let mut unmatched = Vec::new();
        if let Some(ips) = ip_addresses {
            devices.retain(|d| ips.contains(&d.ip_address));
            unmatched = ips
                .iter()
                .filter(|ip| !devices.iter().any(|d| &d.ip_address == *ip))
                .map(|ip| {
                    serde_json::json!({
                        "device": ip,
                        "success": false,
                        "error": "no matching device in the cache, nothing was sent",
                    })
                })
                .collect();
        }
        Ok((devices, unmatched))
    }
}

fn error_result(message: impl Into<String>) -> CallToolResult {
    CallToolResult::error(vec![ContentBlock::text(message.into())])
}

/// Result of a bulk tool: `report` with the per-device results added. It is an error if any
/// device failed, like the exit status of a CLI settings write.
fn bulk_result(mut report: serde_json::Value, results: Vec<serde_json::Value>) -> CallToolResult {
    let failed = results.iter().any(|r| r["success"] != true);
    report["total"] = results.len().into();
    report["results"] = results.into();
    let content = vec![ContentBlock::text(format!("{report:#}"))];
    if failed {
        CallToolResult::error(content)
    } else {
        CallToolResult::success(content)
    }
}

// Implement tool methods
impl AxectlMcpServer {
    #[tool(description = "Discover mining devices on the network")]
    async fn discover_devices(
        &self,
        DiscoverDevicesRequest {
            network,
            timeout,
            use_mdns,
        }: DiscoverDevicesRequest,
    ) -> CallToolResult {
        let timeout_secs = timeout.unwrap_or(5);
        let use_mdns = use_mdns.unwrap_or(true);

        // Use the perform_discovery function from the handlers
        match crate::cli::commands::handlers::discovery::perform_discovery(
            network,
            timeout_secs,
            use_mdns,
            self.config.cache_dir.as_deref(),
            false, // color not needed for MCP
        )
        .await
        {
            Ok(devices) => {
                let result = serde_json::json!({
                    "devices": devices,
                    "count": devices.len(),
                });
                CallToolResult::success(vec![ContentBlock::text(
                    serde_json::to_string_pretty(&result).unwrap_or_else(|e| e.to_string()),
                )])
            }
            Err(e) => {
                CallToolResult::error(vec![ContentBlock::text(format!("Discovery failed: {e}"))])
            }
        }
    }

    #[tool(description = "List known devices with optional statistics")]
    async fn list_devices(
        &self,
        ListDevicesRequest {
            all,
            no_stats,
            device_type,
        }: ListDevicesRequest,
    ) -> CallToolResult {
        let cache_dir = match get_cache_dir(self.config.cache_dir.as_deref()) {
            Ok(dir) => dir,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!(
                    "Error getting cache dir: {e}"
                ))]);
            }
        };

        let cache = DeviceCache::load(cache_dir.as_ref()).unwrap_or_default();

        // Get devices based on filter
        let mut devices = if let Some(filter_type) = device_type {
            let device_filter = match DeviceFilter::from_str(&filter_type) {
                Ok(device_filter) => device_filter,
                Err(e) => return error_result(e),
            };
            if all.unwrap_or(false) {
                cache.get_devices_by_filter(device_filter)
            } else {
                cache.get_online_devices_by_filter(device_filter)
            }
        } else if all.unwrap_or(false) {
            cache.get_all_devices()
        } else {
            cache.get_devices_by_status(crate::api::models::DeviceStatus::Online)
        };

        // Fetch stats if not skipped
        if !no_stats.unwrap_or(false) {
            for device in &mut devices {
                if let Ok(client) = AxeOsClient::new(&device.ip_address)
                    && let Ok(_stats) = client.get_system_stats().await
                {
                    // Update device with latest stats
                    device.last_seen = chrono::Utc::now();
                }
            }
        }

        let result = serde_json::json!({
            "devices": devices,
            "count": devices.len(),
            "cached": true,
        });

        CallToolResult::success(vec![ContentBlock::text(
            serde_json::to_string_pretty(&result).unwrap_or_else(|e| e.to_string()),
        )])
    }

    #[tool(description = "Get statistics for a specific device")]
    async fn get_device_stats(
        &self,
        GetDeviceStatsRequest { device }: GetDeviceStatsRequest,
    ) -> CallToolResult {
        let device_info = match self.get_device_from_cache(&device).await {
            Ok(d) => d,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!("Error: {e}"))]);
            }
        };

        let client = match AxeOsClient::new(&device_info.ip_address) {
            Ok(c) => c,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!(
                    "Error creating client: {e}"
                ))]);
            }
        };

        match client.get_system_stats().await {
            Ok(stats) => CallToolResult::success(vec![ContentBlock::text(
                serde_json::to_string_pretty(&stats).unwrap_or_else(|e| e.to_string()),
            )]),
            Err(e) => CallToolResult::error(vec![ContentBlock::text(format!(
                "Failed to get stats: {e}"
            ))]),
        }
    }

    #[tool(description = "Get configuration for a specific device")]
    async fn get_device_config(
        &self,
        GetDeviceConfigRequest { device }: GetDeviceConfigRequest,
    ) -> CallToolResult {
        let device_info = match self.get_device_from_cache(&device).await {
            Ok(d) => d,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!("Error: {e}"))]);
            }
        };

        let client = match AxeOsClient::new(&device_info.ip_address) {
            Ok(c) => c,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!(
                    "Error creating client: {e}"
                ))]);
            }
        };

        match client.get_system_info().await {
            Ok(info) => CallToolResult::success(vec![ContentBlock::text(
                serde_json::to_string_pretty(&info).unwrap_or_else(|e| e.to_string()),
            )]),
            Err(e) => CallToolResult::error(vec![ContentBlock::text(format!(
                "Failed to get config: {e}"
            ))]),
        }
    }

    #[tool(description = "Set fan speed for a device")]
    async fn set_fan_speed(
        &self,
        SetFanSpeedRequest { device, speed }: SetFanSpeedRequest,
    ) -> CallToolResult {
        if speed > 100 {
            return CallToolResult::error(vec![ContentBlock::text(
                "Fan speed must be between 0 and 100",
            )]);
        }

        let device_info = match self.get_device_from_cache(&device).await {
            Ok(d) => d,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!("Error: {e}"))]);
            }
        };

        let client = match AxeOsClient::new(&device_info.ip_address) {
            Ok(c) => c,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!(
                    "Error creating client: {e}"
                ))]);
            }
        };

        match client.set_fan_speed(speed).await {
            Ok(result) => {
                let text = serde_json::to_string_pretty(&result).unwrap_or_else(|e| e.to_string());
                if result.success {
                    CallToolResult::success(vec![ContentBlock::text(text)])
                } else {
                    CallToolResult::error(vec![ContentBlock::text(text)])
                }
            }
            Err(e) => CallToolResult::error(vec![ContentBlock::text(format!(
                "Failed to set fan speed: {e}"
            ))]),
        }
    }

    #[tool(description = "Restart a device")]
    async fn restart_device(
        &self,
        RestartDeviceRequest { device }: RestartDeviceRequest,
    ) -> CallToolResult {
        let device_info = match self.get_device_from_cache(&device).await {
            Ok(d) => d,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!("Error: {e}"))]);
            }
        };

        let client = match AxeOsClient::new(&device_info.ip_address) {
            Ok(c) => c,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!(
                    "Error creating client: {e}"
                ))]);
            }
        };

        match client.restart_system().await {
            Ok(result) if !result.success => error_result(result.message),
            Ok(result) => CallToolResult::success(vec![ContentBlock::text(
                serde_json::to_string_pretty(&result).unwrap_or_else(|e| e.to_string()),
            )]),
            Err(e) => CallToolResult::error(vec![ContentBlock::text(format!(
                "Failed to restart device: {e}"
            ))]),
        }
    }

    #[tool(description = "Update device settings")]
    async fn update_settings(
        &self,
        UpdateSettingsRequest { device, settings }: UpdateSettingsRequest,
    ) -> CallToolResult {
        let device_info = match self.get_device_from_cache(&device).await {
            Ok(d) => d,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!("Error: {e}"))]);
            }
        };

        let client = match AxeOsClient::new(&device_info.ip_address) {
            Ok(c) => c,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!(
                    "Error creating client: {e}"
                ))]);
            }
        };

        let update = match SettingsUpdate::from_value(&settings) {
            Ok(update) => update,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!(
                    "Invalid settings: {e}"
                ))]);
            }
        };

        // The write is checked by reading the settings back; only "updated" is a success.
        let result = client.write_settings(&update).await.to_command_result();
        let text = serde_json::to_string_pretty(&result).unwrap_or_else(|e| e.to_string());
        if result.success {
            CallToolResult::success(vec![ContentBlock::text(text)])
        } else {
            CallToolResult::error(vec![ContentBlock::text(text)])
        }
    }

    #[tool(description = "Scan for WiFi networks on a device")]
    async fn wifi_scan(&self, WifiScanRequest { device }: WifiScanRequest) -> CallToolResult {
        let device_info = match self.get_device_from_cache(&device).await {
            Ok(d) => d,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!("Error: {e}"))]);
            }
        };

        let client = match AxeOsClient::new(&device_info.ip_address) {
            Ok(c) => c,
            Err(e) => {
                return CallToolResult::error(vec![ContentBlock::text(format!(
                    "Error creating client: {e}"
                ))]);
            }
        };

        match client.scan_wifi().await {
            Ok(result) => CallToolResult::success(vec![ContentBlock::text(
                serde_json::to_string_pretty(&result).unwrap_or_else(|e| e.to_string()),
            )]),
            Err(e) => CallToolResult::error(vec![ContentBlock::text(format!(
                "Failed to scan WiFi: {e}"
            ))]),
        }
    }

    #[tool(description = "Restart multiple devices")]
    async fn bulk_restart(
        &self,
        BulkRestartRequest {
            device_type,
            ip_addresses,
            all,
        }: BulkRestartRequest,
    ) -> CallToolResult {
        let (devices, mut results) =
            match self.bulk_targets(device_type.as_deref(), ip_addresses.as_deref(), all) {
                Ok(targets) => targets,
                Err(e) => return error_result(format!("Nothing was restarted: {e:#}")),
            };

        for device in devices {
            let restarted = match AxeOsClient::new(&device.ip_address) {
                Ok(client) => client.restart_system().await,
                Err(e) => Err(e),
            };
            let error = match restarted {
                Ok(result) if result.success => None,
                Ok(result) => Some(result.message),
                Err(e) => Some(e.to_string()),
            };
            results.push(serde_json::json!({
                "device": device.name,
                "success": error.is_none(),
                "error": error,
            }));
        }

        bulk_result(serde_json::json!({}), results)
    }

    #[tool(description = "Set fan speed on multiple devices")]
    async fn bulk_set_fan_speed(
        &self,
        BulkSetFanSpeedRequest {
            speed,
            device_type,
            ip_addresses,
            all,
        }: BulkSetFanSpeedRequest,
    ) -> CallToolResult {
        if speed > 100 {
            return CallToolResult::error(vec![ContentBlock::text(
                "Fan speed must be between 0 and 100",
            )]);
        }

        let (devices, mut results) =
            match self.bulk_targets(device_type.as_deref(), ip_addresses.as_deref(), all) {
                Ok(targets) => targets,
                Err(e) => return error_result(format!("Nothing was sent: {e:#}")),
            };

        for device in devices {
            let client = match AxeOsClient::new(&device.ip_address) {
                Ok(c) => c,
                Err(e) => {
                    results.push(serde_json::json!({
                        "device": device.name,
                        "success": false,
                        "error": e.to_string(),
                    }));
                    continue;
                }
            };

            match client.set_fan_speed(speed).await {
                Ok(result) => {
                    results.push(serde_json::json!({
                        "device": device.name,
                        "success": result.success,
                        "fan_speed": speed,
                        "message": result.message,
                        "result": result.data,
                    }));
                }
                Err(e) => {
                    results.push(serde_json::json!({
                        "device": device.name,
                        "success": false,
                        "error": e.to_string(),
                    }));
                }
            }
        }

        bulk_result(serde_json::json!({}), results)
    }

    #[tool(
        description = "Update bitcoin address on multiple devices (appends hostname automatically)"
    )]
    async fn bulk_update_bitcoin_address(
        &self,
        BulkUpdateBitcoinAddressRequest {
            bitcoin_address,
            device_type,
            ip_addresses,
            all,
        }: BulkUpdateBitcoinAddressRequest,
    ) -> CallToolResult {
        if let Err(e) = ensure_payout_address(&bitcoin_address) {
            return error_result(e.to_string());
        }
        let (devices, mut results) =
            match self.bulk_targets(device_type.as_deref(), ip_addresses.as_deref(), all) {
                Ok(targets) => targets,
                Err(e) => return error_result(format!("Nothing was sent: {e:#}")),
            };

        for device in devices {
            let client = match AxeOsClient::new(&device.ip_address) {
                Ok(c) => c,
                Err(e) => {
                    results.push(serde_json::json!({
                        "device": device.name,
                        "success": false,
                        "error": e.to_string(),
                    }));
                    continue;
                }
            };

            // Get device's hostname
            match client.get_info_json_retrying().await {
                Ok(current) => {
                    let Some(hostname) = current.get("hostname").and_then(|h| h.as_str()) else {
                        results.push(serde_json::json!({
                            "device": device.name,
                            "success": false,
                            "error": "Device did not report its hostname",
                        }));
                        continue;
                    };
                    // Construct pool_user with bitcoin_address.hostname format
                    let pool_user = format!("{bitcoin_address}.{hostname}");
                    let update = SettingsUpdate::pool_user(&pool_user);
                    let outcome = client.write_settings_with_current(&current, &update).await;
                    results.push(serde_json::json!({
                        "device": device.name,
                        "success": outcome.is_updated(),
                        "status": outcome.status,
                        "pool_user": pool_user,
                        "fields": outcome.fields,
                        "restart_required_for": outcome.restart_required_for,
                        "error": outcome.error,
                    }));
                }
                Err(e) => {
                    results.push(serde_json::json!({
                        "device": device.name,
                        "success": false,
                        "error": format!("Failed to get device info: {}", e),
                    }));
                }
            }
        }

        bulk_result(
            serde_json::json!({ "bitcoin_address": bitcoin_address }),
            results,
        )
    }
}

// Helper function to create a Tool with proper types
fn create_tool(name: &'static str, description: &'static str, schema: serde_json::Value) -> Tool {
    Tool::new(
        name,
        description,
        Arc::new(schema.as_object().unwrap().clone()),
    )
}

// Implement ServerHandler trait
impl ServerHandler for AxectlMcpServer {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
    }

    async fn list_tools(
        &self,
        _request: Option<PaginatedRequestParams>,
        _context: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, McpError> {
        let tools = vec![
            create_tool(
                "discover_devices",
                "Discover mining devices on the network",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "network": {
                            "type": "string",
                            "description": "Network range to scan (auto-detected if not specified)"
                        },
                        "timeout": {
                            "type": "integer",
                            "description": "Discovery timeout in seconds"
                        },
                        "use_mdns": {
                            "type": "boolean",
                            "description": "Enable mDNS discovery"
                        }
                    }
                }),
            ),
            create_tool(
                "list_devices",
                "List known devices with optional statistics",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "all": {
                            "type": "boolean",
                            "description": "Include offline devices"
                        },
                        "no_stats": {
                            "type": "boolean",
                            "description": "Skip fetching live statistics"
                        },
                        "device_type": {
                            "type": "string",
                            "description": "Filter by device type (e.g., bitaxe-gamma, nerdqaxe-plus)"
                        }
                    }
                }),
            ),
            create_tool(
                "get_device_stats",
                "Get statistics for a specific device",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "device": {
                            "type": "string",
                            "description": "Device name or IP address"
                        }
                    },
                    "required": ["device"]
                }),
            ),
            create_tool(
                "get_device_config",
                "Get configuration for a specific device",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "device": {
                            "type": "string",
                            "description": "Device name or IP address"
                        }
                    },
                    "required": ["device"]
                }),
            ),
            create_tool(
                "set_fan_speed",
                "Set fan speed for a device",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "device": {
                            "type": "string",
                            "description": "Device name or IP address"
                        },
                        "speed": {
                            "type": "integer",
                            "description": "Fan speed percentage (0-100)"
                        }
                    },
                    "required": ["device", "speed"]
                }),
            ),
            create_tool(
                "restart_device",
                "Restart a device",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "device": {
                            "type": "string",
                            "description": "Device name or IP address"
                        }
                    },
                    "required": ["device"]
                }),
            ),
            create_tool(
                "update_settings",
                "Update device settings",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "device": {
                            "type": "string",
                            "description": "Device name or IP address"
                        },
                        "settings": {
                            "type": "object",
                            "description": "Settings as a JSON object using the firmware's setting names, e.g. stratumURL, stratumPort, stratumUser, frequency, coreVoltage"
                        }
                    },
                    "required": ["device", "settings"]
                }),
            ),
            create_tool(
                "wifi_scan",
                "Scan for WiFi networks on a device",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "device": {
                            "type": "string",
                            "description": "Device name or IP address"
                        }
                    },
                    "required": ["device"]
                }),
            ),
            create_tool(
                "bulk_restart",
                "Restart multiple devices",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "device_type": {
                            "type": "string",
                            "description": "Device type filter (e.g., bitaxe-gamma)"
                        },
                        "ip_addresses": {
                            "type": "array",
                            "items": { "type": "string" },
                            "description": "List of IP addresses"
                        },
                        "all": {
                            "type": "boolean",
                            "description": "Target all devices"
                        }
                    }
                }),
            ),
            create_tool(
                "bulk_set_fan_speed",
                "Set fan speed on multiple devices",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "speed": {
                            "type": "integer",
                            "description": "Fan speed percentage (0-100)"
                        },
                        "device_type": {
                            "type": "string",
                            "description": "Device type filter"
                        },
                        "ip_addresses": {
                            "type": "array",
                            "items": { "type": "string" },
                            "description": "List of IP addresses"
                        },
                        "all": {
                            "type": "boolean",
                            "description": "Target all devices"
                        }
                    },
                    "required": ["speed"]
                }),
            ),
            create_tool(
                "bulk_update_bitcoin_address",
                "Update bitcoin address on multiple devices (appends hostname automatically)",
                serde_json::json!({
                    "type": "object",
                    "properties": {
                        "bitcoin_address": {
                            "type": "string",
                            "description": "Bitcoin address (hostname will be appended automatically)"
                        },
                        "device_type": {
                            "type": "string",
                            "description": "Device type filter"
                        },
                        "ip_addresses": {
                            "type": "array",
                            "items": { "type": "string" },
                            "description": "List of IP addresses"
                        },
                        "all": {
                            "type": "boolean",
                            "description": "Target all devices"
                        }
                    },
                    "required": ["bitcoin_address"]
                }),
            ),
        ];

        Ok(ListToolsResult::with_all_items(tools))
    }

    async fn call_tool(
        &self,
        request: CallToolRequestParams,
        _context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, McpError> {
        // Get arguments or use empty object if none provided
        let args = request.arguments.unwrap_or_default();
        let args_value = serde_json::Value::Object(args);

        // Match tool name and dispatch to appropriate method
        match request.name.as_ref() {
            "discover_devices" => {
                let params: DiscoverDevicesRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.discover_devices(params).await.into())
            }
            "list_devices" => {
                let params: ListDevicesRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.list_devices(params).await.into())
            }
            "get_device_stats" => {
                let params: GetDeviceStatsRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.get_device_stats(params).await.into())
            }
            "get_device_config" => {
                let params: GetDeviceConfigRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.get_device_config(params).await.into())
            }
            "set_fan_speed" => {
                let params: SetFanSpeedRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.set_fan_speed(params).await.into())
            }
            "restart_device" => {
                let params: RestartDeviceRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.restart_device(params).await.into())
            }
            "update_settings" => {
                let params: UpdateSettingsRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.update_settings(params).await.into())
            }
            "wifi_scan" => {
                let params: WifiScanRequest =
                    serde_json::from_value(args_value.clone()).map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.wifi_scan(params).await.into())
            }
            "bulk_restart" => {
                let params: BulkRestartRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.bulk_restart(params).await.into())
            }
            "bulk_set_fan_speed" => {
                let params: BulkSetFanSpeedRequest = serde_json::from_value(args_value.clone())
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.bulk_set_fan_speed(params).await.into())
            }
            "bulk_update_bitcoin_address" => {
                let params: BulkUpdateBitcoinAddressRequest = serde_json::from_value(args_value)
                    .map_err(|e| {
                        McpError::invalid_params(format!("Invalid parameters: {}", e), None)
                    })?;
                Ok(self.bulk_update_bitcoin_address(params).await.into())
            }
            _ => Err(McpError::invalid_request(
                format!("Unknown tool: {}", request.name),
                None,
            )),
        }
    }
}

// DeviceFilter already has FromStr implementation in api::models
use std::str::FromStr;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::fake_device::{FakeDevice, FakeFirmware, axeos_v2_15_info, nerdqaxe_v1_0_info};
    use crate::api::{DeviceStatus, DeviceType};
    use rmcp::model::ErrorCode;
    use rmcp::service::ServiceError;
    use serde_json::{Value, json};

    const PAYOUT: &str = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4";

    /// A Bitaxe Gamma and a NerdQAxe++ on loopback, and a server whose cache lists both.
    struct Fleet {
        gamma: FakeDevice,
        nerdqaxe: FakeDevice,
        server: AxectlMcpServer,
        _dir: tempfile::TempDir,
    }

    impl Fleet {
        async fn start() -> Result<Self> {
            let gamma = FakeDevice::start(axeos_v2_15_info(), FakeFirmware::AxeOsPools).await?;
            let nerdqaxe =
                FakeDevice::start(nerdqaxe_v1_0_info(), FakeFirmware::NerdQaxeV1_0).await?;
            let dir = tempfile::tempdir()?;
            let mut cache = DeviceCache::new();
            for (fake, device_type) in [
                (&gamma, DeviceType::BitaxeGamma),
                (&nerdqaxe, DeviceType::NerdqaxePlus),
            ] {
                cache.add_device(Device {
                    name: device_type.to_string(),
                    ip_address: fake.address.clone(),
                    device_type,
                    serial_number: None,
                    status: DeviceStatus::Online,
                    discovered_at: chrono::Utc::now(),
                    last_seen: chrono::Utc::now(),
                    stats: None,
                });
            }
            cache.save(dir.path())?;
            let server = AxectlMcpServer::new(McpServerConfig {
                cache_dir: Some(dir.path().to_path_buf()),
            });
            Ok(Self {
                gamma,
                nerdqaxe,
                server,
                _dir: dir,
            })
        }

        /// Run every bulk tool with the same selector.
        async fn run_bulk_tools(
            &self,
            device_type: Option<&str>,
            ip_addresses: Option<Vec<String>>,
            all: Option<bool>,
        ) -> [CallToolResult; 3] {
            let device_type = device_type.map(String::from);
            [
                self.server
                    .bulk_restart(BulkRestartRequest {
                        device_type: device_type.clone(),
                        ip_addresses: ip_addresses.clone(),
                        all,
                    })
                    .await,
                self.server
                    .bulk_set_fan_speed(BulkSetFanSpeedRequest {
                        speed: 70,
                        device_type: device_type.clone(),
                        ip_addresses: ip_addresses.clone(),
                        all,
                    })
                    .await,
                self.server
                    .bulk_update_bitcoin_address(BulkUpdateBitcoinAddressRequest {
                        bitcoin_address: PAYOUT.to_string(),
                        device_type,
                        ip_addresses,
                        all,
                    })
                    .await,
            ]
        }
    }

    /// (restarts, settings writes) a device received.
    fn touched(device: &FakeDevice) -> Result<(usize, usize)> {
        Ok((device.restarts()?, device.patches()?.len()))
    }

    #[tokio::test]
    async fn test_bulk_tools_refuse_an_unknown_device_type() -> Result<()> {
        let fleet = Fleet::start().await?;
        for name in ["bitaxe-gama", "gamma", ""] {
            for all in [None, Some(true)] {
                for result in fleet.run_bulk_tools(Some(name), None, all).await {
                    assert_eq!(result.is_error, Some(true), "'{name}'");
                }
            }
        }
        for result in fleet.run_bulk_tools(None, None, None).await {
            assert_eq!(result.is_error, Some(true));
        }
        assert_eq!(touched(&fleet.gamma)?, (0, 0));
        assert_eq!(touched(&fleet.nerdqaxe)?, (0, 0));

        let listed = fleet
            .server
            .list_devices(ListDevicesRequest {
                all: Some(true),
                no_stats: Some(true),
                device_type: Some("bitaxe-gama".to_string()),
            })
            .await;
        assert_eq!(listed.is_error, Some(true));
        Ok(())
    }

    #[tokio::test]
    async fn test_bulk_tools_take_a_listed_device_type() -> Result<()> {
        let fleet = Fleet::start().await?;
        // The spelling list_devices prints.
        let listed = serde_json::to_value(DeviceType::BitaxeGamma)?;
        for result in fleet.run_bulk_tools(listed.as_str(), None, None).await {
            assert_eq!(result.is_error, Some(false), "{result:?}");
        }
        assert_eq!(touched(&fleet.gamma)?, (1, 2));
        assert_eq!(touched(&fleet.nerdqaxe)?, (0, 0));
        Ok(())
    }

    #[tokio::test]
    async fn test_bulk_tools_report_addresses_that_match_no_device() -> Result<()> {
        let fleet = Fleet::start().await?;
        // The NerdQAxe++ is cached, but is not the requested type.
        let ips = vec![fleet.gamma.address.clone(), fleet.nerdqaxe.address.clone()];
        for result in fleet
            .run_bulk_tools(Some("bitaxe-gamma"), Some(ips), None)
            .await
        {
            assert_eq!(result.is_error, Some(true));
            let text = &result.content[0].as_text().expect("text content").text;
            let report: Value = serde_json::from_str(text)?;
            assert_eq!(report["total"], 2);
            assert_eq!(
                report["results"][0]["device"],
                json!(fleet.nerdqaxe.address)
            );
            assert_eq!(report["results"][0]["success"], false);
            assert_eq!(report["results"][1]["success"], true);
        }
        assert_eq!(touched(&fleet.gamma)?, (1, 2));
        assert_eq!(touched(&fleet.nerdqaxe)?, (0, 0));
        Ok(())
    }

    #[tokio::test]
    async fn test_unsafe_writes_never_reach_a_device() -> Result<()> {
        let fleet = Fleet::start().await?;
        for bitcoin_address in ["", "bc1qnew"] {
            let result = fleet
                .server
                .bulk_update_bitcoin_address(BulkUpdateBitcoinAddressRequest {
                    bitcoin_address: bitcoin_address.to_string(),
                    device_type: None,
                    ip_addresses: None,
                    all: Some(true),
                })
                .await;
            assert_eq!(result.is_error, Some(true), "'{bitcoin_address}'");
        }
        for settings in [
            json!({"coreVoltage": 65535}),
            json!({"frequency": 100000}),
            json!({"overheat_temp": 9999}),
            json!({"stratumUser": ""}),
        ] {
            let result = fleet
                .server
                .update_settings(UpdateSettingsRequest {
                    device: fleet.nerdqaxe.address.clone(),
                    settings: settings.clone(),
                })
                .await;
            assert_eq!(result.is_error, Some(true), "{settings}");
        }
        assert_eq!(touched(&fleet.gamma)?, (0, 0));
        assert_eq!(touched(&fleet.nerdqaxe)?, (0, 0));
        Ok(())
    }

    #[tokio::test]
    async fn test_mcp_server_list_tools_and_call_tool() {
        let temp_dir = tempfile::tempdir().expect("create tempdir");
        let server = AxectlMcpServer::new(McpServerConfig {
            cache_dir: Some(temp_dir.path().to_path_buf()),
        });

        let info = server.get_info();
        assert!(info.capabilities.tools.is_some());

        let (server_io, client_io) = tokio::io::duplex(64 * 1024);
        let server_task = tokio::spawn(async move {
            let service = server.serve(server_io).await?;
            service.waiting().await?;
            Ok::<_, anyhow::Error>(())
        });

        let client = ().serve(client_io).await.expect("connect mcp client");

        let tools_result = client.list_tools(None).await.expect("list_tools");
        let tool_names: Vec<&str> = tools_result.tools.iter().map(|t| t.name.as_ref()).collect();
        assert_eq!(
            tool_names,
            vec![
                "discover_devices",
                "list_devices",
                "get_device_stats",
                "get_device_config",
                "set_fan_speed",
                "restart_device",
                "update_settings",
                "wifi_scan",
                "bulk_restart",
                "bulk_set_fan_speed",
                "bulk_update_bitcoin_address",
            ]
        );

        let list_res = client
            .call_tool(
                CallToolRequestParams::new("list_devices").with_arguments(
                    serde_json::json!({ "no_stats": true })
                        .as_object()
                        .unwrap()
                        .clone(),
                ),
            )
            .await
            .expect("call list_devices");
        assert_eq!(list_res.is_error, Some(false));
        let text = list_res.content[0]
            .as_text()
            .expect("text content block")
            .text
            .as_str();
        let parsed: serde_json::Value = serde_json::from_str(text).expect("valid json");
        assert_eq!(parsed["count"], 0);
        assert_eq!(parsed["cached"], true);

        let fan_err = client
            .call_tool(
                CallToolRequestParams::new("set_fan_speed").with_arguments(
                    serde_json::json!({ "device": "miner-1", "speed": 101 })
                        .as_object()
                        .unwrap()
                        .clone(),
                ),
            )
            .await
            .expect("call set_fan_speed");
        assert_eq!(fan_err.is_error, Some(true));

        let unknown_err = client
            .call_tool(CallToolRequestParams::new("nonexistent_tool"))
            .await
            .expect_err("unknown tool should error");
        match unknown_err {
            ServiceError::McpError(err) => assert_eq!(err.code, ErrorCode::INVALID_REQUEST),
            other => panic!("expected McpError INVALID_REQUEST, got {other:?}"),
        }

        let invalid_params_err = client
            .call_tool(CallToolRequestParams::new("get_device_stats"))
            .await
            .expect_err("missing required param should error");
        match invalid_params_err {
            ServiceError::McpError(err) => assert_eq!(err.code, ErrorCode::INVALID_PARAMS),
            other => panic!("expected McpError INVALID_PARAMS, got {other:?}"),
        }

        client.cancel().await.expect("cancel client");
        let _ = server_task.await;
    }
}
