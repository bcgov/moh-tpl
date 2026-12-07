public with sharing class TPL_CustomSettingsController {

    // Method to retrieve hierarchy custom setting values
    @AuraEnabled(cacheable=true)
    public static TPL_Outage_Message_Settings__c getHierarchyCustomSetting() {
        // Retrieve the hierarchy custom setting values for the current user's profile
        return TPL_Outage_Message_Settings__c.getOrgDefaults();
    }
}