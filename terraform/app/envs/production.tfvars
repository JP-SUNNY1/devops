# Production: more headroom, quieter logs, longer retention, 1-minute metrics.
environment                = "production"
instance_type              = "t3.small"
log_level                  = "info"
log_retention_days         = 30
enable_detailed_monitoring = true
initial_image_tag          = "1.0.0"
# Public service. Put a load balancer or CDN in front and restrict this to
# its address range when one exists.
allowed_ingress_cidrs = ["0.0.0.0/0"]
