@{
    Severity     = @('Error', 'Warning')

    ExcludeRules = @(
        # Console output is the user interface of this interactive deployment script.
        'PSAvoidUsingWriteHost'

        # Changes are gated by -Mode Simulate|Install (Simulate is the default) rather than -WhatIf/-Confirm.
        'PSUseShouldProcessForStateChangingFunctions'
    )
}
