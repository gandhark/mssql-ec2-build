# Requirement: Automate Microsoft SQL Server Installation and Configuration on AWS EC2

## 1. Current Setup

We currently use AWS-provided Windows Server AMIs with Microsoft SQL Server License Included to provision SQL Server EC2 instances.

The AMI comes with SQL Server pre-installed on the default `C:` drive. However, our infrastructure requirement is to maintain a dedicated drive structure for SQL Server binaries, logs, and database backups.

As a result, after provisioning an EC2 instance using Terraform, we currently perform the following manual steps:

1. Log in to the newly provisioned EC2 instance.
2. Navigate to the SQL Server installation/setup files available in the AMI.
3. Uninstall the pre-installed SQL Server instance from the default `C:` drive.
4. Reinstall SQL Server using a domain service account.
5. Configure the installation paths as per the required drive structure.

## 2. Required Drive Structure

The SQL Server installation and associated files must be configured as follows:

| Drive | Purpose |
|---|---|
| C: | Windows Operating System |
| D: | SQL Server Program Files and Installation Binaries |
| I: | SQL Server Transaction Logs |
| F: | SQL Server Database Backups (Full and Incremental) |

Full and incremental database backups are generated through scheduled SQL Server Agent jobs. These jobs and their associated backup configurations must be maintained as part of the automated setup.

## 3. Automation Requirement

We need to automate the complete SQL Server reinstallation and configuration process to eliminate the current manual intervention.

The automation should be triggered automatically after the EC2 instance has been provisioned and successfully joined to the Active Directory domain.

The expected workflow is:

1. Terraform provisions the Windows EC2 instance using the AWS SQL Server License Included AMI.
2. Terraform provisions and attaches the required EBS volumes.
3. The existing domain-join automation executes successfully.
4. Once the EC2 instance is domain-joined, the SQL Server installation automation is triggered.
5. The automation connects to the instance using an authorized domain service account.
6. It uninstalls the pre-installed SQL Server instance from the `C:` drive.
7. It reinstalls SQL Server using the installation media available on the AMI, configuring the installation and data paths as per the required drive structure.
8. It configures the SQL Server services, database file locations, log locations, and backup locations.
9. It creates or configures the required SQL Server Agent jobs for scheduled full and incremental backups.
10. It validates the SQL Server installation and configuration and reports the execution status.

## 4. Expected Outcome

The objective is to achieve an end-to-end automated SQL Server EC2 provisioning process using Terraform, followed by automated SQL Server reinstallation and configuration.

The entire process should execute without requiring manual RDP access or intervention after the EC2 instance has successfully joined the domain.

The automation should also be repeatable, reliable, and capable of handling future SQL Server EC2 provisioning requests using the same standardized configuration.