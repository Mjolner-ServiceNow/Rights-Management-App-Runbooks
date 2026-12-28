# Stand-ins for the ActiveDirectory cmdlets, which CI does not have, for the tests of the
# runbooks that create and update AD objects. Dot-source in BeforeAll; each test mocks
# what it needs. The parameters exist so the mocks can bind them. Remove-RmaAdStub
# removes them again in AfterAll.

if (-not ('RmaTest.ADIdentityNotFoundException' -as [type])) {
    Add-Type -TypeDefinition 'namespace RmaTest { public class ADIdentityNotFoundException : System.Exception { public ADIdentityNotFoundException(string m) : base(m) {} } }'
}

function global:Get-ADDomain {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Server, [pscredential] $Credential)
}

function global:Get-ADRootDSE {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Server, [pscredential] $Credential)
}

function global:Get-ADObject {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $LDAPFilter, $SearchBase, $SearchScope, $Properties, $Server, [pscredential] $Credential)
}

function global:Get-ADUser {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $Properties, $Server, [pscredential] $Credential)
}

function global:Get-ADGroup {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $Properties, $Server, [pscredential] $Credential)
}

function global:Get-ADOrganizationalUnit {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $LDAPFilter, $SearchBase, $SearchScope, $Properties, $Server, [pscredential] $Credential)
}

function global:New-ADUser {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Name, $DisplayName, $SamAccountName, $UserPrincipalName, $Path, [securestring] $AccountPassword, $Enabled, [bool] $ChangePasswordAtLogon, [switch] $PassThru, $GivenName, $Surname, $Manager, $AccountExpirationDate, $OtherAttributes, $Title, $Office, $PostalCode, $City, $Company, $EmailAddress, $OfficePhone, $MobilePhone, $Department, $EmployeeID, $EmployeeNumber, $Description, $StreetAddress, $Server, [pscredential] $Credential)
}

function global:New-ADGroup {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Name, $SamAccountName, $GroupScope, $GroupCategory, [switch] $PassThru, $Description, $ManagedBy, $OtherAttributes, $Path, $Server, [pscredential] $Credential)
}

function global:New-ADOrganizationalUnit {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Name, $Path, [switch] $PassThru, $Description, $City, $Country, $Server, [pscredential] $Credential)
}

function global:Add-ADGroupMember {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $Members, $MemberTimeToLive, $Server, [pscredential] $Credential)
}

function global:Set-ADUser {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '', Justification = 'PasswordNeverExpires and CannotChangePassword are flags, not passwords. Named as the cmdlet names them.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $Replace, $Clear, $SamAccountName, $UserPrincipalName, $Manager, [Nullable[bool]] $PasswordNeverExpires, [Nullable[bool]] $CannotChangePassword, $Server, [pscredential] $Credential)
}

function global:Set-ADGroup {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $Replace, $Clear, $ManagedBy, $GroupScope, $GroupCategory, $Server, [pscredential] $Credential)
}

function global:Set-ADOrganizationalUnit {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $Replace, $Clear, $Server, [pscredential] $Credential)
}

function global:Rename-ADObject {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $NewName, $Server, [pscredential] $Credential)
}

function global:Move-ADObject {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
    [CmdletBinding()]
    param($Identity, $TargetPath, $Server, [pscredential] $Credential)
}

function global:Remove-RmaAdStub {
    foreach ($name in @('Get-ADDomain', 'Get-ADRootDSE', 'Get-ADObject', 'Get-ADUser', 'Get-ADGroup', 'Get-ADOrganizationalUnit', 'New-ADUser', 'New-ADGroup', 'New-ADOrganizationalUnit', 'Add-ADGroupMember', 'Set-ADUser', 'Set-ADGroup', 'Set-ADOrganizationalUnit', 'Rename-ADObject', 'Move-ADObject', 'Remove-RmaAdStub')) {
        Remove-Item -Path "Function:\$name" -ErrorAction SilentlyContinue
    }
}
