# Skill groups contributed by the prefs layer. See Get-AgentRoles for how layers compose into roles.
@{
    skillGroups = @{
        writing       = @('kql-techniques', 'drafting-for-others')
        monitoring    = @('long-running-monitoring')
    }
    # Any session may learn its plan or workstream id, so every role gets prat's skill that records it.
    everyRoleSkillGroups = @('sessionFocus')
}
# OmitFromCoverageReport: a unit test would just restate it - static skill-group data
